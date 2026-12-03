# nginx ufficiale, fissato per digest (issue #29).
# Alpine e non Debian: il server ha Docker 18.09, il cui profilo seccomp non conosce clone3,
# che le glibc recenti delle immagini Debian usano. musl non lo usa.
# Per aggiornare: nuovo tag e nuovo digest, poi scripts/aggiorna-immagine.sh prova.
FROM nginx:1.30.8-alpine@sha256:8eb04fe3b385090e9aa02961f77398ad09b6bf33ab07f6669a5bb7acce22c0d3

# Il server di esempio dell'immagine ascolterebbe sulla 80 accanto ai nostri.
RUN rm -f /etc/nginx/conf.d/default.conf

# Copiato e non montato: un file montato da solo resta quello vecchio quando git lo sostituisce.
# Un cambio a nginx.conf richiede quindi di ricostruire l'immagine.
COPY conf/nginx.conf /etc/nginx/nginx.conf

EXPOSE 80
EXPOSE 443
