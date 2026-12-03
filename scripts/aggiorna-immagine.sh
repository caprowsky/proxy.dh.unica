#!/bin/bash
# Cambio dell'immagine del proxy con prova generale, foto, verifica e rollback (issue #29).
#
# Uso, sul server come utente dhwp:
#   scripts/aggiorna-immagine.sh prova     prova generale in un progetto compose a parte (n2rprova), con porte
#                                           solo su 127.0.0.1 (28080/28443): parte dall'immagine in uso, applica
#                                           quella nuova, torna indietro, confronta ogni passo con la produzione
#                                           e alla fine controlla che la produzione non sia cambiata. Si lancia
#                                           da un clone del branch (es. /home/dhwp/proxy-prova).
#   scripts/aggiorna-immagine.sh foto      salva lo stato di tutti i nomi serviti dalla produzione
#   scripts/aggiorna-immagine.sh applica   conserva l'immagine in uso col tag $TAG_PRIMA, ricostruisce dal
#                                           Dockerfile del checkout di produzione, ricrea il container, verifica
#   scripts/aggiorna-immagine.sh verifica  confronta la produzione con la foto fatta da applica
#   scripts/aggiorna-immagine.sh rollback  rimette l'immagine $TAG_PRIMA e ricrea il container (pochi secondi);
#                                           dopo serve il git revert del merge
#
# Stato confrontato: per ogni server_name di sites-enabled codice HTTP e Location della radice in http e https e
# impronta SHA-256 del certificato; in più le sonde fisse di SONDE (password sbagliata, file ACME, accesso solo VPN).
# Non si confrontano l'header Server, che cambia apposta, né il contenuto delle pagine.
# Uscita: 0 tutto uguale, 1 differenze nel confronto, 2 errore.
set -euo pipefail

# docker-compose 1.23 fa prevalere queste variabili su -p/.env: con COMPOSE_PROJECT_NAME esportata nella shell
# la prova lavorerebbe sul progetto di produzione.
unset COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PATH_SEPARATOR

SELF=$(readlink -f "$0")
SRC=$(cd "$(dirname "$SELF")/.." && pwd)            # checkout che contiene questo script
PROXY_DIR=${PROXY_DIR:-/home/dhwp/proxy.dh.unica}   # checkout di produzione, aggiornato dall'auto-deploy
SITES=${SITES:-$PROXY_DIR/sites-enabled}
PROGETTO=${PROGETTO:-dhunica_proxy}                 # progetto compose (etichetta del container)
SERVICE=${SERVICE:-main-nginx}
CONTAINER=${CONTAINER:-dhunica_proxypass}
IMAGE="${PROGETTO}_${SERVICE}"                      # nome che docker-compose dà all'immagine costruita
TAG_PRIMA=${TAG_PRIMA:-pre-nginx2root-20261203}
PORT_HTTP=${PORT_HTTP:-80}
PORT_HTTPS=${PORT_HTTPS:-443}
OUT=${OUT:-$PROXY_DIR/logs/nginx2root}

# Progetto di prova: costanti, non si cambiano dall'ambiente (finiscono in down, rm -f e rm -rf)
readonly PROVA_PROGETTO=n2rprova
readonly PROVA_SERVICE=prova-nginx
readonly PROVA_CONTAINER=n2rprova_proxypass
readonly PROVA_DIR=$HOME/proxy-prova-sandbox
readonly PROVA_HTTP=28080
readonly PROVA_HTTPS=28443
readonly MAX_RUMORE=6        # righe di differenza tollerate fra produzione e progetto di prova con la stessa immagine

# Sonde fisse oltre alla radice di ogni nome: schema host percorso credenziali-sbagliate(0/1)
SONDE=(
    "https storia.dh.unica.it /almanaccostampasarda/ 1"            # htpasswd letto dal worker: 401, non 500
    "https patrimonio-web.archiviostorico.unica.it / 1"            # idem, autenticazione sull'intero server
    "http aiucd2026.unica.it /.well-known/acme-challenge/test.txt 0"   # webroot ACME dei rinnovi
    "http atlante.atliteg.org /.well-known/acme-challenge/test.txt 0"
    "https musica.dh.unica.it /labimus 0"                         # solo dalla VPN: 403
)

ora() { date '+%Y%m%d-%H%M%S'; }
log() { echo "[$(date '+%H:%M:%S')] $*"; }
fail() { echo "ERRORE: $*" >&2; exit 2; }

# docker-compose sempre con progetto e file espliciti
dc() { (cd "$PROXY_DIR" && docker-compose -p "$PROGETTO" -f "$PROXY_DIR/docker-compose.yml" "$@"); }

# Il container deve appartenere al progetto e al servizio attesi: è da qui che si ricava il nome dell'immagine
controlla_progetto() {
    local etichette
    etichette=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}}' "$CONTAINER" 2>/dev/null) \
        || fail "manca il container $CONTAINER"
    [ "$etichette" = "$PROGETTO $SERVICE" ] || fail "$CONTAINER appartiene a «$etichette», non a «$PROGETTO $SERVICE»"
    docker image inspect "$IMAGE:latest" >/dev/null 2>&1 || fail "manca l'immagine $IMAGE:latest"
}

# server_name di tutti i file che nginx include (sites-enabled/*), senza _, espressioni regolari e jolly
nomi() {
    sed -n 's/^[[:space:]]*server_name[[:space:]]\{1,\}\([^;]*\);.*/\1/p' "$SITES"/* \
        | tr -s ' \t' '\n' | grep -vE '^(_|~.*|.*\*.*)?$' | sort -u
}

togli_porta() {  # togli_porta <location> <porta http> <porta https>
    echo "$1" | sed -E "s#^(https?://[^/:]+):($2|$3)(/|\$)#\\1\\3#"
}

# Una riga per nome e schema (nome, schema, codice, Location, impronta del certificato) e una per sonda fissa
foto() {  # foto <porta http> <porta https> <file>
    local ph=$1 ps=$2 file=$3 n r loc fp sonda schema host percorso cred porta tot zero elenco
    elenco=$(nomi || true)
    [ -n "$elenco" ] || fail "nessun server_name in $SITES"
    : > "$file"
    for n in $elenco; do
        r=$(curl -s -o /dev/null -m 20 --resolve "$n:$ph:127.0.0.1" -w '%{http_code} %{redirect_url}' "http://$n:$ph/" || true)
        loc=$(togli_porta "${r#* }" "$ph" "$ps")
        printf '%s\thttp\t%s\t%s\t-\n' "$n" "${r%% *}" "${loc:--}" >> "$file"
        r=$(curl -sk -o /dev/null -m 20 --resolve "$n:$ps:127.0.0.1" -w '%{http_code} %{redirect_url}' "https://$n:$ps/" || true)
        loc=$(togli_porta "${r#* }" "$ph" "$ps")
        fp=$(echo | timeout 15 openssl s_client -connect "127.0.0.1:$ps" -servername "$n" 2>/dev/null \
            | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true)
        printf '%s\thttps\t%s\t%s\t%s\n' "$n" "${r%% *}" "${loc:--}" "${fp:--}" >> "$file"
    done
    for sonda in "${SONDE[@]}"; do
        read -r schema host percorso cred <<< "$sonda"
        if [ "$schema" = https ]; then porta=$ps; else porta=$ph; fi
        local auth=()
        if [ "$cred" = 1 ]; then auth=(-u "n2r-sonda:password-sbagliata"); fi
        r=$(curl -sk -o /dev/null -m 20 ${auth[@]+"${auth[@]}"} --resolve "$host:$porta:127.0.0.1" -w '%{http_code} %{redirect_url}' \
            "$schema://$host:$porta$percorso" || true)
        loc=$(togli_porta "${r#* }" "$ph" "$ps")
        printf '%s\t%s:%s\t%s\t%s\t-\n' "$host" "$schema" "$percorso" "${r%% *}" "${loc:--}" >> "$file"
    done
    tot=$(wc -l < "$file")
    zero=$(awk -F'\t' '$3 == "000"' "$file" | wc -l)
    [ $((zero * 2)) -lt "$tot" ] || fail "$zero risposte su $tot senza esito (000) da 127.0.0.1:$ph/$ps: l'istanza non risponde"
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
    local f
    f="$OUT/foto-$(ora).tsv"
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

avviso_rollback() {
    echo "" >&2
    echo ">>> Il cambio non è andato a buon fine. Per tornare all'immagine di prima: $SELF rollback" >&2
}

cmd_applica() {
    grep -q '^FROM nginx:' "$PROXY_DIR/Dockerfile" || fail "$PROXY_DIR/Dockerfile non è quello nuovo: il merge è arrivato?"
    [ -f "$PROXY_DIR/.dockerignore" ] || fail "manca $PROXY_DIR/.dockerignore: la build impacchetterebbe logs/ e .git"
    controlla_progetto
    local in_uso latest prima f
    in_uso=$(docker inspect -f '{{.Image}}' "$CONTAINER")
    latest=$(docker image inspect -f '{{.Id}}' "$IMAGE:latest")
    if prima=$(docker image inspect -f '{{.Id}}' "$IMAGE:$TAG_PRIMA" 2>/dev/null); then
        [ "$prima" = "$in_uso" ] || fail "$IMAGE:$TAG_PRIMA esiste già e non è l'immagine in uso: applica è già stato fatto? Non la sovrascrivo"
    else
        [ "$latest" = "$in_uso" ] || fail "$CONTAINER non usa $IMAGE:latest: qualcuno ha ricostruito senza ricreare. Da capire prima di procedere"
        docker image tag "$in_uso" "$IMAGE:$TAG_PRIMA"
    fi
    log "immagine in uso conservata come $IMAGE:$TAG_PRIMA (${in_uso:7:12})"

    mkdir -p "$OUT"
    docker inspect "$CONTAINER" > "$OUT/container-prima-$(ora).json"
    f="$OUT/foto-prima-$(ora).tsv"
    log "foto prima del cambio"
    foto "$PORT_HTTP" "$PORT_HTTPS" "$f"
    ln -sfn "$(basename "$f")" "$OUT/ultima-foto-prima"

    trap avviso_rollback EXIT
    log "costruzione dell'immagine e ricreazione di $CONTAINER"
    dc build "$SERVICE"
    dc up -d "$SERVICE"
    [ "$(docker inspect -f '{{.Image}}' "$CONTAINER")" != "$in_uso" ] || fail "$CONTAINER usa ancora l'immagine di prima"
    attendi "$CONTAINER"
    if cmd_verifica; then
        trap - EXIT
        log "cambio fatto, nessuna differenza. L'immagine di prima resta come $IMAGE:$TAG_PRIMA"
    else
        echo "Il proxy risponde in modo diverso da prima (vedi sopra)." >&2
        exit 1
    fi
}

cmd_rollback() {
    local prima nuova
    prima=$(docker image inspect -f '{{.Id}}' "$IMAGE:$TAG_PRIMA" 2>/dev/null) || fail "manca $IMAGE:$TAG_PRIMA"
    if docker inspect "$CONTAINER" >/dev/null 2>&1; then
        controlla_progetto
        nuova=$(docker inspect -f '{{.Image}}' "$CONTAINER")
        if [ "$nuova" != "$prima" ]; then
            docker image tag "$nuova" "$IMAGE:annullata-$(ora)"   # resta per capire che cosa non andava
        fi
    fi
    docker image tag "$IMAGE:$TAG_PRIMA" "$IMAGE:latest"
    if ! dc up -d "$SERVICE"; then
        echo "ERRORE: up -d fallito. $IMAGE:latest punta già all'immagine di prima: controllare con" >&2
        echo "  docker ps -a; docker logs $CONTAINER; cd $PROXY_DIR && docker-compose -p $PROGETTO up -d $SERVICE" >&2
        exit 2
    fi
    [ "$(docker inspect -f '{{.Image}}' "$CONTAINER")" = "$prima" ] || fail "$CONTAINER non usa $IMAGE:$TAG_PRIMA"
    attendi "$CONTAINER"
    log "rollback fatto. Adesso git revert del merge: senza, il prossimo docker-compose build ricostruisce la versione nuova"
    if [ -e "$OUT/ultima-foto-prima" ]; then cmd_verifica || true; fi
}

# ---- prova generale ----------------------------------------------------------------------------------------

stato_produzione() {
    echo "$(docker inspect -f '{{.Id}} {{.Image}} {{.State.StartedAt}}' "$CONTAINER" 2>/dev/null)" \
         "$(docker image inspect -f '{{.Id}}' "$IMAGE:latest" 2>/dev/null)"
}

pulisci_prova() {
    if [ -f "$PROVA_DIR/docker-compose.yml" ]; then
        (cd "$PROVA_DIR" && docker-compose -p "$PROVA_PROGETTO" -f "$PROVA_DIR/docker-compose.yml" down >/dev/null 2>&1) || true
    fi
    docker rm -f "$PROVA_CONTAINER" >/dev/null 2>&1 || true
    docker image ls --format '{{.Repository}}:{{.Tag}}' "${PROVA_PROGETTO}_${PROVA_SERVICE}" \
        | xargs -r docker image rm >/dev/null 2>&1 || true   # solo i tag del progetto di prova, senza -f
    rm -rf "$PROVA_DIR"
}

fine_prova() {
    local esito=$?
    pulisci_prova
    if [ "$(stato_produzione)" = "$PRODUZIONE_PRIMA" ]; then
        log "produzione controllata: stesso container, stessa immagine, stesso avvio di prima della prova"
    else
        echo "ERRORE GRAVE: la produzione è cambiata durante la prova" >&2
        echo "  prima: $PRODUZIONE_PRIMA" >&2
        echo "  dopo:  $(stato_produzione)" >&2
        esito=2
    fi
    exit "$esito"
}

compose_di_prova() {  # compose_di_prova <file>: compose di produzione reso innocuo
    sed -e "s#^  $SERVICE:\$#  $PROVA_SERVICE:#" \
        -e "s#container_name: $CONTAINER\$#container_name: $PROVA_CONTAINER#" \
        -e "s#restart: always#restart: \"no\"#" \
        -e "s#- \"80:80\"#- \"127.0.0.1:$PROVA_HTTP:80\"#" \
        -e "s#- \"443:443\"#- \"127.0.0.1:$PROVA_HTTPS:443\"#" \
        -e "s#- \./\(sites-enabled\|html\|redirect\|ssl-proof\|htpassword\):\(/[^ ]*\)\$#- $PROXY_DIR/\1:\2:ro#" \
        -e "s#- \(/etc/letsencrypt\|/etc/digicertca\):\(/[^ ]*\)\$#- \1:\2:ro#" \
        -e '/- \.\/logs\/nginx:/d' \
        "$PROXY_DIR/docker-compose.yml" > "$1"
    # La rete di default del progetto di prova è quella della produzione, esterna: down non la rimuove
    # (docker-compose.yml non finisce con un a capo: si parte con una riga nuova)
    printf '\n  default:\n    external:\n      name: %s_default\n' "$PROGETTO" >> "$1"
    if grep -qE "\"(80|443):|container_name: $CONTAINER\$|^  $SERVICE:|- \./|restart: always" "$1" \
        || [ "$(grep -cE '^[[:space:]]+- /.*:ro$' "$1")" -ne 7 ] \
        || ! grep -q "^  $PROVA_SERVICE:\$" "$1"; then
        cat "$1" >&2
        fail "il compose di prova non è isolato dalla produzione"
    fi
}

cmd_prova() {
    [ "$SRC" != "$(readlink -f "$PROXY_DIR")" ] || fail "prova si lancia da un clone del branch, non dal checkout di produzione"
    [ "$(readlink -m "$PROVA_DIR")" != "$(readlink -f "$PROXY_DIR")" ] || fail "PROVA_DIR coincide con la produzione"
    if [ "$PROVA_CONTAINER" = "$CONTAINER" ] || [ "$PROVA_PROGETTO" = "$PROGETTO" ]; then
        fail "nomi di prova uguali alla produzione"
    fi
    controlla_progetto
    docker network inspect "${PROGETTO}_default" >/dev/null 2>&1 || fail "manca la rete ${PROGETTO}_default"

    local d=$PROVA_DIR r in_uso nuova uscita esito_base esito_applica esito_rollback illeggibili
    r="$PROXY_DIR/logs/nginx2root/prova-$(ora)"
    mkdir -p "$r"
    PRODUZIONE_PRIMA=$(stato_produzione)
    pulisci_prova
    trap fine_prova EXIT
    [ -z "$(docker ps -aq --filter "label=com.docker.compose.project=$PROVA_PROGETTO")" ] || fail "restano container del progetto $PROVA_PROGETTO"

    mkdir -p "$d"
    cp "$SRC/Dockerfile" "$SRC/.dockerignore" "$d/"
    cp -r "$SRC/conf" "$d/"
    compose_di_prova "$d/docker-compose.yml"
    cp "$d/docker-compose.yml" "$r/docker-compose.prova.yml"
    local vars=(PROXY_DIR="$d" SITES="$SITES" PROGETTO="$PROVA_PROGETTO" SERVICE="$PROVA_SERVICE"
                CONTAINER="$PROVA_CONTAINER" PORT_HTTP="$PROVA_HTTP" PORT_HTTPS="$PROVA_HTTPS"
                OUT="$r/applica" TAG_PRIMA="$TAG_PRIMA")
    local dcp=(docker-compose -p "$PROVA_PROGETTO" -f "$d/docker-compose.yml")

    in_uso=$(docker inspect -f '{{.Image}}' "$CONTAINER")
    docker image tag "$in_uso" "${PROVA_PROGETTO}_${PROVA_SERVICE}:latest"
    log "1/3 progetto di prova con l'immagine in uso in produzione (${in_uso:7:12})"
    (cd "$d" && "${dcp[@]}" up -d "$PROVA_SERVICE")
    attendi "$PROVA_CONTAINER"
    foto "$PORT_HTTP" "$PORT_HTTPS" "$r/produzione.tsv"
    foto "$PROVA_HTTP" "$PROVA_HTTPS" "$r/prova-immagine-in-uso.tsv"
    if confronta "$r/produzione.tsv" "$r/prova-immagine-in-uso.tsv" "$r/1-base.diff"; then
        esito_base=uguale
    else
        [ "$(grep -c '^[<>]' "$r/1-base.diff")" -le "$MAX_RUMORE" ] \
            || fail "con la stessa immagine il progetto di prova risponde troppo diversamente dalla produzione"
        esito_base="$(grep -c '^[<>]' "$r/1-base.diff") righe diverse con la stessa immagine: rumore di fondo"
    fi

    log "2/3 applica nel progetto di prova"
    uscita=0
    env "${vars[@]}" "$SELF" applica || uscita=$?
    case $uscita in
        0) esito_applica="nessuna differenza" ;;
        1) esito_applica="DIFFERENZE (vedi sopra e $r/applica/*.diff)" ;;
        *) fail "applica è fallito nel progetto di prova (uscita $uscita)" ;;
    esac
    nuova=$(docker inspect -f '{{.Image}}' "$PROVA_CONTAINER")
    [ "$nuova" != "$in_uso" ] || fail "applica non ha cambiato l'immagine del progetto di prova"
    illeggibili=$(docker exec -u nginx "$PROVA_CONTAINER" sh -c \
        'for f in /etc/password_custom/.htpasswd_* /var/www/ssl-proof/*/.well-known/acme-challenge/*; do
             [ -e "$f" ] || continue; cat "$f" >/dev/null 2>&1 || echo "$f"; done' || echo "controllo non riuscito")
    [ -z "$illeggibili" ] || fail "file che l'utente nginx non riesce a leggere: $illeggibili"
    log "l'utente nginx legge tutti gli htpasswd e i file ACME"
    docker image tag "$nuova" "$IMAGE:prova"   # così applica in produzione la ritrova nella cache

    log "3/3 rollback nel progetto di prova"
    env "${vars[@]}" "$SELF" rollback > "$r/rollback.log" 2>&1 || { cat "$r/rollback.log" >&2; fail "rollback fallito"; }
    cat "$r/rollback.log"
    [ "$(docker inspect -f '{{.Image}}' "$PROVA_CONTAINER")" = "$in_uso" ] || fail "dopo il rollback il progetto di prova non usa l'immagine di prima"
    foto "$PROVA_HTTP" "$PROVA_HTTPS" "$r/prova-dopo-rollback.tsv"
    if confronta "$r/prova-immagine-in-uso.tsv" "$r/prova-dopo-rollback.tsv" "$r/3-rollback.diff"; then
        esito_rollback="torna identico a prima"
    else
        esito_rollback="DIVERSO da prima"
    fi

    cat <<EOF

== Esito della prova ($r)
nomi controllati:                    $(nomi | wc -l) più ${#SONDE[@]} sonde fisse, in http e https
progetto di prova vs produzione:     $esito_base
applica (immagine nuova vs vecchia): $esito_applica
rollback:                            $esito_rollback
immagine nuova:                      $IMAGE:prova (${nuova:7:12}), $(docker run --rm --entrypoint nginx "$IMAGE:prova" -v 2>&1)
EOF
}

case "${1:-}" in
    prova) cmd_prova ;;
    foto) cmd_foto ;;
    applica) cmd_applica ;;
    verifica) cmd_verifica ;;
    rollback) cmd_rollback ;;
    *) sed -n '2,20p' "$SELF" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
