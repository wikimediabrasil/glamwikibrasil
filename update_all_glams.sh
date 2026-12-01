#!/bin/bash
# update_all_glams.sh
# Usa a API REST do Toolforge Jobs Framework diretamente via curl.
# Funciona tanto no bastion quanto dentro de containers Kubernetes.

THRESHOLD=4000
SRC=/data/project/glamwikibrasil/www/python/src
LOG_DIR=/data/project/glamwikibrasil/logs
GLAM_LIST=$LOG_DIR/glam_list.txt
DRY_RUN=false

for arg in "$@"; do
    if [ "$arg" = "--dry-run" ]; then
        DRY_RUN=true
    fi
done

mkdir -p "$LOG_DIR"

# ─── Configuração da API ─────────────────────────────────────────────────────
TOOL_HOME=/data/project/glamwikibrasil
CERT="$TOOL_HOME/.toolskube/client.crt"
KEY="$TOOL_HOME/.toolskube/client.key"
API="https://api.svc.tools.eqiad1.wikimedia.cloud:30003"
TOOL="glamwikibrasil"
JOBS_URL="$API/jobs/v1/tool/$TOOL/jobs/"

if [ ! -f "$CERT" ] || [ ! -f "$KEY" ]; then
    echo "ERRO: Certificados TLS não encontrados em $TOOL_HOME/.toolskube/"
    exit 1
fi

# ─── Funções da API ──────────────────────────────────────────────────────────

api_delete() {
    local name="$1"
    curl -sk -o /dev/null \
        --cert "$CERT" --key "$KEY" \
        -X DELETE "$JOBS_URL$name/"
}

api_run() {
    local payload="$1"
    local name
    name=$(echo "$payload" | python3 -c "import sys,json; print(json.load(sys.stdin)['name'])")

    if [ "$DRY_RUN" = true ]; then
        echo "  WOULD POST: $name"
        return 0
    fi

    api_delete "$name"
    sleep 1

    local http_code
    http_code=$(curl -sk -o /tmp/tjf_response.json -w "%{http_code}" \
        --cert "$CERT" --key "$KEY" \
        -X POST "$JOBS_URL" \
        -H "Content-Type: application/json" \
        -d "$payload")

    if [ "$http_code" -eq 200 ] || [ "$http_code" -eq 201 ]; then
        echo "  OK (HTTP $http_code)"
        return 0
    else
        echo "  FALHA (HTTP $http_code)"
        cat /tmp/tjf_response.json 2>/dev/null
        echo ""
        return 1
    fi
}

echo "================================================="
echo "GLAM Wiki Brasil Monthly Update"
echo "Started: $(date)"
echo "Dry run: $DRY_RUN"
echo "================================================="

# ─── Step 0: Gerar lista de GLAMs ───────────────────────────────────────────
echo ">>> Step 0: Gerando lista de GLAMs..."

if [ "$DRY_RUN" = true ]; then
    echo "  WOULD SUBMIT: generate-glam-list"
    echo "  (dry run: usando lista existente)"
else
    rm -f "$GLAM_LIST"

    echo -n "  Submetendo generate-glam-list... "
    api_run '{
        "name": "generate-glam-list",
        "cmd": "/data/project/glamwikibrasil/www/python/src/generate_glam_list.py",
        "imagename": "python3.11",
        "filelog": true,
        "emails": "onfailure",
        "mount": "all",
        "memory": "512Mi",
        "cpu": "1.0"
    }'

    if [ $? -ne 0 ]; then
        echo "ERRO: Não foi possível submeter generate-glam-list."
        exit 1
    fi

    echo "  Aguardando arquivo de lista de GLAMs..."
    for i in $(seq 1 20); do
        if [ -s "$GLAM_LIST" ]; then break; fi
        echo "    tentativa $i/20..."
        sleep 10
    done

    if [ ! -s "$GLAM_LIST" ]; then
        echo "ERRO: Arquivo de lista não encontrado em $GLAM_LIST após espera."
        exit 1
    fi
fi

if [ ! -s "$GLAM_LIST" ]; then
    echo "ERRO: Nenhuma lista de GLAMs em $GLAM_LIST"
    exit 1
fi

TOTAL=$(wc -l < "$GLAM_LIST")
echo "Encontrados $TOTAL GLAMs."
echo "================================================="

# ─── Prepara script batch para GLAMs pequenos ───────────────────────────────
SMALL_SCRIPT=$SRC/run_small_glams.sh
cat > "$SMALL_SCRIPT" <<'SCRIPT_HEADER'
#!/bin/bash
source /data/project/glamwikibrasil/www/python/venv/bin/activate
cd /data/project/glamwikibrasil/www/python/src

SCRIPT_HEADER

SMALL_COUNT=0
LARGE_COUNT=0

# ─── Processa cada GLAM ─────────────────────────────────────────────────────
# com a subshell anterior (| while...) as variáveis acima não eram atualizadas
while read pk count; do
    if [[ ! "$pk" =~ ^Q[0-9]+$ ]] || [[ ! "$count" =~ ^[0-9]+$ ]]; then
        echo "Pulando linha inválida: '$pk $count'"
        continue
    fi

    JOB_NAME="update-$(echo $pk | tr '[:upper:]' '[:lower:]')"

    if [ "$count" -ge "$THRESHOLD" ]; then
        echo -n "Job solo para $pk ($count arquivos)... "

        api_run "{
            \"name\": \"$JOB_NAME\",
            \"cmd\": \"/data/project/glamwikibrasil/www/python/src/run_glam_update.py $pk\",
            \"imagename\": \"python3.11\",
            \"filelog\": true,
            \"filelog_stdout\": \"$LOG_DIR/update_${pk}.out\",
            \"filelog_stderr\": \"$LOG_DIR/update_${pk}.err\",
            \"emails\": \"onfailure\",
            \"mount\": \"all\",
            \"memory\": \"2Gi\",
            \"cpu\": \"1.0\"
        }"

        [ $? -eq 0 ] && LARGE_COUNT=$((LARGE_COUNT + 1))
        sleep 2
    else
        echo "echo '--- $pk ($count arquivos) ---'" >> "$SMALL_SCRIPT"
        echo "/data/project/glamwikibrasil/www/python/src/run_glam_update.py $pk" >> "$SMALL_SCRIPT"
        echo "" >> "$SMALL_SCRIPT"
        SMALL_COUNT=$((SMALL_COUNT + 1))
    fi
done < <(sort -t' ' -k2 -n "$GLAM_LIST")

# ─── Submete job batch para GLAMs pequenos ──────────────────────────────────
if [ "$SMALL_COUNT" -gt 0 ]; then
    chmod +x "$SMALL_SCRIPT"
    echo ""
    echo -n "Job batch para $SMALL_COUNT GLAMs pequenos... "

    api_run "{
        \"name\": \"update-small-glams\",
        \"cmd\": \"/data/project/glamwikibrasil/www/python/src/run_small_glams.sh\",
        \"imagename\": \"python3.11\",
        \"filelog\": true,
        \"filelog_stdout\": \"$LOG_DIR/update_small_glams.out\",
        \"filelog_stderr\": \"$LOG_DIR/update_small_glams.err\",
        \"emails\": \"onfailure\",
        \"mount\": \"all\",
        \"memory\": \"1Gi\",
        \"cpu\": \"1.0\"
    }"
fi

echo ""
echo "================================================="
echo "Concluído em: $(date)"
echo "GLAMs grandes (jobs solo): $LARGE_COUNT"
echo "GLAMs pequenos (job batch): $SMALL_COUNT"
echo ""
echo "Monitorar com:"
echo "  curl -sk --cert \$CERT --key \$KEY $JOBS_URL | python3 -m json.tool"
echo "  tail -f $LOG_DIR/update_small_glams.out"
echo "================================================="
