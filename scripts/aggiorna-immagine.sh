#!/bin/bash
# Cambio dell'immagine del proxy con prova generale, foto, verifica e rollback (issue #29).
#
# Uso, sul server come utente dhwp:
#   scripts/aggiorna-immagine.sh prova     prova generale in un progetto compose a parte, con porte solo su
#                                           127.0.0.1 (28080/28443): parte dall'immagine in uso, applica quella
#                                           nuova, torna indietro, e confronta ogni passo con la produzione,
#                                           che non viene toccata. Si lancia da un clone del branch
#                                           (per esempio /home/dhwp/proxy-prova), non dal checkout di produzione.
#   scripts/aggiorna-immagine.sh foto      salva lo stato di tutti i nomi serviti dalla produzione
#   scripts/aggiorna-immagine.sh applica   conserva l'immagine in uso col tag $TAG_PRIMA, ricostruisce dal
#                                           Dockerfile del checkout di produzione, ricrea il container, verifica
#   scripts/aggiorna-immagine.sh verifica  confronta la produzione con la foto fatta da applica
#   scripts/aggiorna-immagine.sh rollback  rimette l'immagine $TAG_PRIMA e ricrea il container (pochi secondi);
#                                           dopo serve il git revert del merge
#
# Lo stato confrontato, per ogni server_name di sites-enabled: codice HTTP e Location della radice in http e
# https, impronta SHA-256 del certificato. Non si confrontano l'header Server, che cambia apposta, né il
# contenuto delle pagine. Le foto vanno in logs/nginx2root/ del checkout di produzione (logs/ è fuori da git).
set -euo pipefail

SELF=$(readlink -f "$0")
SRC=$(cd "$(dirname "$SELF")/.." && pwd)            # checkout che contiene questo script
PROXY_DIR=${PROXY_DIR:-/home/dhwp/proxy.dh.unica}   # checkout di produzione, aggiornato dall'auto-deploy
SITES=${SITES:-$PROXY_DIR/sites-enabled}
CONTAINER=${CONTAINER:-dhunica_proxypass}
SERVICE=${SERVICE:-main-nginx}
IMAGE=${IMAGE:-dhunica_proxy_main-nginx}            # nome che docker-compose dà all'immagine costruita
TAG_PRIMA=${TAG_PRIMA:-pre-nginx2root-20261203}
PORT_HTTP=${PORT_HTTP:-80}
PORT_HTTPS=${PORT_HTTPS:-443}
OUT=${OUT:-$PROXY_DIR/logs/nginx2root}
PROVA_PROGETTO=${PROVA_PROGETTO:-n2rprova}
PROVA_DIR=${PROVA_DIR:-$HOME/proxy-prova-sandbox}
PROVA_HTTP=28080
PROVA_HTTPS=28443

ora() { date '+%Y%m%d-%H%M%S'; }
log() { echo "[$(date '+%H:%M:%S')] $*"; }
fail() { echo "ERRORE: $*" >&2; exit 1; }

# server_name di tutti i file che nginx include (sites-enabled/*), senza _, espressioni regolari e jolly
nomi() {
    sed -n 's/^[[:space:]]*server_name[[:space:]]\{1,\}\([^;]*\);.*/\1/p' "$SITES"/* \
        | tr -s ' \t' '\n' | grep -vE '^(_|~.*|.*\*.*)?$' | sort -u
}

# Una riga per nome e schema: nome, schema, codice, Location (senza la porta di prova), impronta del certificato
foto() {  # foto <porta http> <porta https> <file>
    local ph=$1 ps=$2 file=$3 n r code loc fp
    : > "$file"
    for n in $(nomi); do
        r=$(curl -s -o /dev/null -m 20 --resolve "$n:$ph:127.0.0.1" -w '%{http_code} %{redirect_url}' "http://$n:$ph/" || true)
        code=${r%% *}; loc=$(echo "${r#* }" | sed -E "s#^(https?://[^/:]+):($ph|$ps)(/|\$)#\\1\\3#")
        printf '%s\thttp\t%s\t%s\t-\n' "$n" "$code" "${loc:--}" >> "$file"
        r=$(curl -sk -o /dev/null -m 20 --resolve "$n:$ps:127.0.0.1" -w '%{http_code} %{redirect_url}' "https://$n:$ps/" || true)
        code=${r%% *}; loc=$(echo "${r#* }" | sed -E "s#^(https?://[^/:]+):($ph|$ps)(/|\$)#\\1\\3#")
        fp=$(echo | timeout 15 openssl s_client -connect "127.0.0.1:$ps" -servername "$n" 2>/dev/null \
            | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true)
        printf '%s\thttps\t%s\t%s\t%s\n' "$n" "$code" "${loc:--}" "${fp:--}" >> "$file"
    done
}

confronta() {  # confronta <prima> <dopo> <file diff>: 0 se uguali
    if diff <(sort "$1") <(sort "$2") > "$3"; then
        log "nessuna differenza ($(wc -l < "$2") righe: $(basename "$1") = $(basename "$2"))"
        return 0
    fi
    log "differenze fra $(basename "$1") (<) e $(basename "$2") (>):"
    cat "$3"
    return 1
}

# Il container deve essere in esecuzione, non in un ciclo di riavvii, e nginx -t deve passare
attendi() {  # attendi <container>
    local c=$1 _
    for _ in $(seq 1 20); do
        [ "$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null)" = true ] && break
        sleep 1
    done
    sleep 3
    if [ "$(docker inspect -f '{{.State.Running}} {{.State.Restarting}}' "$c" 2>/dev/null)" != "true false" ]; then
        docker logs --tail 30 "$c" >&2 || true
        fail "$c non è in esecuzione"
    fi
    if ! docker exec "$c" nginx -t >/dev/null 2>&1; then
        docker exec "$c" nginx -t >&2 || true
        fail "nginx -t fallisce in $c"
    fi
    log "$c in esecuzione: $(docker exec "$c" nginx -v 2>&1)"
}

cmd_foto() {
    mkdir -p "$OUT"
    local f; f="$OUT/foto-$(ora).tsv"
    foto "$PORT_HTTP" "$PORT_HTTPS" "$f"
    log "foto: $f ($(wc -l < "$f") righe)"
}

cmd_verifica() {
    local prima="$OUT/ultima-foto-prima" f
    [ -e "$prima" ] || fail "nessuna foto prima in $OUT: la fa applica"
    f="$OUT/foto-dopo-$(ora).tsv"
    foto "$PORT_HTTP" "$PORT_HTTPS" "$f"
    confronta "$prima" "$f" "$f.diff"
}

cmd_applica() {
    grep -q '^FROM nginx:' "$PROXY_DIR/Dockerfile" || fail "$PROXY_DIR/Dockerfile non è quello nuovo: il merge è arrivato?"
    docker inspect "$CONTAINER" >/dev/null 2>&1 || fail "manca il container $CONTAINER"
    local in_uso prima f
    in_uso=$(docker inspect -f '{{.Image}}' "$CONTAINER")
    if prima=$(docker image inspect -f '{{.Id}}' "$IMAGE:$TAG_PRIMA" 2>/dev/null); then
        [ "$prima" = "$in_uso" ] || fail "$IMAGE:$TAG_PRIMA esiste già e non è l'immagine in uso: applica è già stato fatto? Non la sovrascrivo"
    else
        docker image tag "$in_uso" "$IMAGE:$TAG_PRIMA"
    fi
    log "immagine in uso conservata come $IMAGE:$TAG_PRIMA (${in_uso:7:12})"

    mkdir -p "$OUT"
    f="$OUT/foto-prima-$(ora).tsv"
    log "foto prima del cambio"
    foto "$PORT_HTTP" "$PORT_HTTPS" "$f"
    ln -sfn "$(basename "$f")" "$OUT/ultima-foto-prima"

    log "costruzione dell'immagine e ricreazione di $CONTAINER"
    if ! (cd "$PROXY_DIR" && docker-compose build "$SERVICE" && docker-compose up -d "$SERVICE"); then
        fail "build o up -d falliti. Per tornare indietro: $SELF rollback"
    fi
    [ "$(docker inspect -f '{{.Image}}' "$CONTAINER")" != "$in_uso" ] || fail "$CONTAINER usa ancora l'immagine di prima"
    attendi "$CONTAINER"
    if ! cmd_verifica; then
        echo "Il proxy risponde in modo diverso da prima. Per tornare indietro: $SELF rollback" >&2
        return 1
    fi
}

cmd_rollback() {
    local prima nuova
    prima=$(docker image inspect -f '{{.Id}}' "$IMAGE:$TAG_PRIMA" 2>/dev/null) || fail "manca $IMAGE:$TAG_PRIMA"
    nuova=$(docker inspect -f '{{.Image}}' "$CONTAINER" 2>/dev/null || true)
    if [ -n "$nuova" ] && [ "$nuova" != "$prima" ]; then
        docker image tag "$nuova" "$IMAGE:annullata-$(ora)"   # resta per capire che cosa non andava
    fi
    docker image tag "$IMAGE:$TAG_PRIMA" "$IMAGE:latest"
    (cd "$PROXY_DIR" && docker-compose up -d "$SERVICE")
    [ "$(docker inspect -f '{{.Image}}' "$CONTAINER")" = "$prima" ] || fail "$CONTAINER non usa $IMAGE:$TAG_PRIMA"
    attendi "$CONTAINER"
    log "rollback fatto. Adesso git revert del merge: senza, il prossimo docker-compose build ricostruisce la versione nuova"
    if [ -e "$OUT/ultima-foto-prima" ]; then cmd_verifica || true; fi
}

pulisci_prova() {
    if [ -f "$PROVA_DIR/docker-compose.yml" ]; then
        (cd "$PROVA_DIR" && docker-compose down >/dev/null 2>&1) || true
    fi
    docker rm -f "${PROVA_PROGETTO}_proxypass" >/dev/null 2>&1 || true
    docker image ls --format '{{.Repository}}:{{.Tag}}' "${PROVA_PROGETTO}_main-nginx" \
        | xargs -r docker image rm >/dev/null 2>&1 || true   # solo i tag del progetto di prova
    rm -rf "$PROVA_DIR"
}

cmd_prova() {
    [ "$SRC" != "$PROXY_DIR" ] || fail "prova si lancia da un clone del branch, non dal checkout di produzione"
    docker inspect "$CONTAINER" >/dev/null 2>&1 || fail "manca il container di produzione $CONTAINER"
    local p=$PROVA_PROGETTO d=$PROVA_DIR r in_uso nuova esito_base esito_applica esito_rollback
    r="$PROXY_DIR/logs/nginx2root/prova-$(ora)"
    mkdir -p "$r"
    pulisci_prova
    trap pulisci_prova EXIT

    # Progetto di prova: stesso compose, ma porte solo su 127.0.0.1, nomi propri, volumi in sola lettura
    # puntati sui file della produzione, niente log su file.
    mkdir -p "$d"
    cp "$SRC/Dockerfile" "$d/"
    cp -r "$SRC/conf" "$d/"
    echo "COMPOSE_PROJECT_NAME=$p" > "$d/.env"
    sed -e "s#container_name: $CONTAINER\$#container_name: ${p}_proxypass#" \
        -e "s#- \"80:80\"#- \"127.0.0.1:$PROVA_HTTP:80\"#" \
        -e "s#- \"443:443\"#- \"127.0.0.1:$PROVA_HTTPS:443\"#" \
        -e "s#- \./\(sites-enabled\|html\|redirect\|ssl-proof\|htpassword\):\(/[^ ]*\)\$#- $PROXY_DIR/\1:\2:ro#" \
        -e "s#- \(/etc/letsencrypt\|/etc/digicertca\):\(/[^ ]*\)\$#- \1:\2:ro#" \
        -e '/- \.\/logs\/nginx:/d' \
        "$PROXY_DIR/docker-compose.yml" > "$d/docker-compose.yml"
    if grep -qE '"(80|443):|container_name: '"$CONTAINER"'$|- \./' "$d/docker-compose.yml" \
        || [ "$(grep -cE '^[[:space:]]+- /.*:ro$' "$d/docker-compose.yml")" -ne 7 ]; then
        cat "$d/docker-compose.yml" >&2
        fail "il compose di prova non è isolato dalla produzione"
    fi
    cp "$d/docker-compose.yml" "$r/docker-compose.prova.yml"

    in_uso=$(docker inspect -f '{{.Image}}' "$CONTAINER")
    docker image tag "$in_uso" "${p}_main-nginx:latest"
    log "1/3 progetto di prova con l'immagine in uso in produzione (${in_uso:7:12})"
    (cd "$d" && docker-compose up -d "$SERVICE")
    attendi "${p}_proxypass"
    foto "$PORT_HTTP" "$PORT_HTTPS" "$r/produzione.tsv"
    foto "$PROVA_HTTP" "$PROVA_HTTPS" "$r/prova-immagine-in-uso.tsv"
    if confronta "$r/produzione.tsv" "$r/prova-immagine-in-uso.tsv" "$r/1-base.diff"; then esito_base=uguale
    else esito_base="DIVERSO: rumore di fondo del progetto di prova, da tenere presente nei passi successivi"; fi

    log "2/3 applica nel progetto di prova"
    local vars=(PROXY_DIR="$d" SITES="$SITES" CONTAINER="${p}_proxypass" IMAGE="${p}_main-nginx"
               PORT_HTTP="$PROVA_HTTP" PORT_HTTPS="$PROVA_HTTPS" OUT="$r/applica")
    if env "${vars[@]}" "$SELF" applica; then esito_applica="nessuna differenza"; else esito_applica="DIFFERENZE (vedi sopra)"; fi
    nuova=$(docker inspect -f '{{.Image}}' "${p}_proxypass")
    [ "$nuova" != "$in_uso" ] || fail "applica non ha cambiato l'immagine del progetto di prova"
    docker image tag "$nuova" "$IMAGE:prova"   # così applica in produzione la ritrova nella cache

    log "3/3 rollback nel progetto di prova"
    env "${vars[@]}" "$SELF" rollback > "$r/rollback.log" 2>&1 || { cat "$r/rollback.log" >&2; fail "rollback fallito"; }
    cat "$r/rollback.log"
    [ "$(docker inspect -f '{{.Image}}' "${p}_proxypass")" = "$in_uso" ] || fail "dopo il rollback il progetto di prova non usa l'immagine di prima"
    foto "$PROVA_HTTP" "$PROVA_HTTPS" "$r/prova-dopo-rollback.tsv"
    if confronta "$r/prova-immagine-in-uso.tsv" "$r/prova-dopo-rollback.tsv" "$r/3-rollback.diff"; then esito_rollback="torna identico a prima"
    else esito_rollback="DIVERSO da prima"; fi

    cat <<EOF

== Esito della prova ($r)
nomi controllati:                   $(nomi | wc -l)
progetto di prova vs produzione:    $esito_base
applica (immagine nuova vs vecchia): $esito_applica
rollback:                           $esito_rollback
immagine nuova:                     $IMAGE:prova (${nuova:7:12}), $(docker run --rm --entrypoint nginx "$IMAGE:prova" -v 2>&1)
La produzione ($CONTAINER) non è stata toccata.
EOF
}

case "${1:-}" in
    prova) cmd_prova ;;
    foto) cmd_foto ;;
    applica) cmd_applica ;;
    verifica) cmd_verifica ;;
    rollback) cmd_rollback ;;
    *) sed -n '2,19p' "$SELF" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
