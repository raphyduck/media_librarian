#!/bin/bash
# Hook de déploiement de media_librarian, lancé APRÈS la mise à jour du clone serveur.
# Rejouable : ne fait ni git, ni kill, ni commande destructive. N'imprime aucun secret.
# Ordre : résolution du bundle, test réel du correctif (locale POSIX), redémarrage
# gracieux du démon, vérification HTTP et du journal d'erreurs.
# Si la vérification échoue : diagnostic en lecture seule sur stderr (journal de
# démarrage, journal d'erreurs, processus du démon, commit du clone), puis exit 1.
set -u

cd "$(dirname "$0")/.." || { echo "ERREUR : racine du clone introuvable" >&2; exit 1; }
RACINE="$(pwd)"
if [ "$RACINE" != "/home/raph/bin/media_librarian" ]; then
  echo "clone inattendu ($RACINE) : démon non touché" >&2
  exit 1
fi

# 1. Bundle et Gemfile
if [ -x /home/raph/.rvm/wrappers/default/bundle ]; then
  BUNDLE=/home/raph/.rvm/wrappers/default/bundle
else
  BUNDLE=bundle
fi
if ! command -v "$BUNDLE" >/dev/null 2>&1; then
  echo "ERREUR : bundle introuvable ($BUNDLE) : démon non touché" >&2
  exit 1
fi
export BUNDLE_GEMFILE="$RACINE/Gemfile"
echo "bundle : $BUNDLE"

# 2. Test réel du correctif sous locale POSIX, AVANT de toucher au démon
MKV='/home/raph/media/Movies/Forbidden Fruits (2026)/Forbidden.Fruits.2026.1080p.web.x264.multi.vo.vf.mkv'
if command -v mkvmerge >/dev/null 2>&1 && [ -f "$MKV" ]; then
  echo "test réel : $MKV"
  SORTIE="$(env -u LC_ALL -u LANG -u LC_CTYPE MEDIA_LIBRARIAN_REAL_MKV="$MKV" "$BUNDLE" exec ruby -Itest test/video_utils_test.rb 2>&1)"
  STATUT=$?
  printf '%s\n' "$SORTIE"
  if [ "$STATUT" -ne 0 ]; then
    echo "ÉCHEC du test réel (code $STATUT) : démon NON redémarré, il reste sur l'ancien code. Clone déjà à jour." >&2
    exit 1
  fi
  echo "test réel : OK"
else
  echo "test réel SAUTÉ : mkvmerge ou média absent (mkvmerge : $(command -v mkvmerge || echo absent) ; média : $([ -f "$MKV" ] && echo présent || echo absent))"
fi

# 3. Redémarrage gracieux du démon (sans LC_ALL hérité)
if pgrep -f "librarian.rb daemon start" >/dev/null 2>&1; then
  "$BUNDLE" exec ruby librarian.rb daemon stop
  ATTENTE=0
  while pgrep -f "librarian.rb daemon start" >/dev/null 2>&1; do
    if [ "$ATTENTE" -ge 600 ]; then
      echo "ERREUR : arrêt demandé mais pas terminé après 600 s : le démon va s'arrêter et NE sera PAS relancé ; relancer à la main (procédure socle-media-librarian, étape 3)" >&2
      exit 1
    fi
    sleep 3
    ATTENTE=$((ATTENTE + 3))
  done
  echo "démon arrêté (attente ${ATTENTE} s)"
else
  echo "démon absent, démarrage direct"
fi

setsid nohup env -u LC_ALL -u LANG -u LC_CTYPE "$BUNDLE" exec ruby librarian.rb daemon start < /dev/null > /tmp/librarian_daemon_start.log 2>&1 &
echo "démon relancé (journal de démarrage : /tmp/librarian_daemon_start.log)"

# 4. Vérifications : HTTP 200 et journal d'erreurs d'une ligne au plus
if ! command -v curl >/dev/null 2>&1; then
  echo "ERREUR : curl absent, vérification impossible" >&2
  exit 1
fi

LOG_ERREURS=/home/raph/.medialibrarian/log/medialibrarian_errors.log
HTTP=""
DEBUT=$SECONDS
while :; do
  HTTP="$(curl -s -o /dev/null -w '%{http_code}' http://192.168.48.1:8888/ 2>/dev/null)"
  [ "$HTTP" = "200" ] && break
  if [ $((SECONDS - DEBUT)) -ge 120 ]; then
    break
  fi
  sleep 3
done
echo "HTTP http://192.168.48.1:8888/ : ${HTTP:-aucune réponse}"

OK=1
[ "$HTTP" = "200" ] || OK=0

if [ -f "$LOG_ERREURS" ]; then
  NB_LIGNES="$(wc -l < "$LOG_ERREURS")"
  echo "journal d'erreurs : $NB_LIGNES ligne(s) ($LOG_ERREURS)"
  [ "$NB_LIGNES" -le 1 ] || OK=0
else
  echo "journal d'erreurs absent ($LOG_ERREURS) : aucune erreur consignée"
fi

if [ "$OK" -eq 1 ]; then
  echo "VÉRIFICATION OK : démon démarré"
  exit 0
fi
echo "VÉRIFICATION ÉCHOUÉE : démon laissé démarré, à examiner" >&2

# 5. Diagnostic en lecture seule (stderr) : n'arrête rien, n'écrit rien.
echo "--- diagnostic : /tmp/librarian_daemon_start.log (200 dernières lignes) ---" >&2
if [ -f /tmp/librarian_daemon_start.log ]; then
  tail -n 200 /tmp/librarian_daemon_start.log >&2 || echo "(lecture impossible)" >&2
else
  echo "(absent)" >&2
fi
echo "--- diagnostic : journal d'erreurs (120 dernières lignes) ---" >&2
if [ -f "$LOG_ERREURS" ]; then
  tail -n 120 "$LOG_ERREURS" >&2 || echo "(lecture impossible)" >&2
else
  echo "(absent)" >&2
fi
echo "--- diagnostic : processus du démon ---" >&2
pgrep -af "librarian.rb daemon" >&2 || echo "(aucun)" >&2
echo "--- diagnostic : état du clone ---" >&2
git -C "$RACINE" log -1 --oneline >&2 2>/dev/null || echo "(git indisponible)" >&2
exit 1
