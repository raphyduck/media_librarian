#!/bin/bash
# Essai : dates de sortie civiles du calendrier et de la collection.
# S'exécute sur le clone déployé de /home/raph/bin/media_librarian (racine du script).
# Lance, un processus par fichier Ruby (la suite complète est rouge/hangante sur master,
# causes préexistantes : dossier infra-medialib-suite-tests-zeitwerk) :
#   bundle exec ruby -Itest <fichier> pour les 6 fichiers calendrier/collection ci-dessous.
#   test/services/calendar_feed_service_test.rb est laissé de côté : il échoue seul pour des
#   causes préexistantes hors périmètre (NoMethodError start_with? sur Array, ligne 828 ;
#   NameError Metadata::VALID_VIDEO_EXT quand il tourne seul), cf. dossier
#   infra-medialib-suite-tests-zeitwerk. Ne pas le réintégrer sans correction de ces causes.
#   puis TZ=Europe/Paris, puis node --test test/web/*.test.js pour UTC, Europe/Paris,
#   America/Los_Angeles, Pacific/Kiritimati.
# Ne modifie rien de persistant : aucune écriture dans le clone, aucun accès réseau,
# aucune base touchée. Seul un journal temporaire est créé et supprimé.
set -u

cd "$(dirname "$0")/../.." || { echo "ERREUR : racine du clone introuvable" >&2; exit 1; }
RACINE="$(pwd)"
if [ ! -f "$RACINE/librarian.rb" ] || [ ! -f "$RACINE/Gemfile" ] || [ ! -d "$RACINE/test" ]; then
  echo "ERREUR : $RACINE n'est pas un clone de media_librarian : essai refusé" >&2
  exit 1
fi
cd "$RACINE" || exit 1

# Résolution de bundle : identique à serveur/essais/tests-torrent-search.sh
if [ -x /home/raph/.rvm/wrappers/default/bundle ]; then
  BUNDLE=/home/raph/.rvm/wrappers/default/bundle
else
  BUNDLE=bundle
fi
if ! command -v "$BUNDLE" >/dev/null 2>&1; then
  echo "ERREUR : bundle introuvable ($BUNDLE)" >&2
  exit 1
fi
export BUNDLE_GEMFILE="$RACINE/Gemfile"
echo "clone : $RACINE"
echo "bundle : $BUNDLE"

NB_ECHECS=0
ETAPES=0
JOURNAL="$(mktemp "${TMPDIR:-/tmp}/tests-calendar.XXXXXX")"
ECHECS_LIBELLES="$(mktemp "${TMPDIR:-/tmp}/tests-calendar-echecs.XXXXXX")"
trap 'rm -f "$JOURNAL" "$ECHECS_LIBELLES"' EXIT INT TERM

lancer() {
  # lancer <libellé> <commande...> : affiche la sortie entière, compte les échecs,
  # garde la sortie de l'étape (JOURNAL) pour le détail final en cas d'échec
  local libelle="$1"; shift
  ETAPES=$((ETAPES + 1))
  echo "== $libelle"
  "$@" 2>&1 | tee "$JOURNAL"
  local statut=${PIPESTATUS[0]}
  if [ "$statut" -eq 0 ]; then
    echo "== OK : $libelle"
  else
    echo "== ÉCHEC ($statut) : $libelle"
    NB_ECHECS=$((NB_ECHECS + 1))
    {
      echo "### $libelle (statut $statut)"
      grep -E '^(Failure|Error)|^[[:space:]]*(Failure|Error):|runs, |^== ÉCHEC|\.rb:[0-9]+:in|Expected|expected|NoMethodError|undefined method' "$JOURNAL" | head -60
      echo "--- 30 dernières lignes de l'étape :"
      tail -n 30 "$JOURNAL"
    } >> "$ECHECS_LIBELLES"
  fi
  return 0
}

FICHIERS_RUBY="
test/app/calendar_test.rb
test/app/calendar_entries_repository_test.rb
test/app/collection_repository_test.rb
test/daemon_routes_test.rb
test/daemon_scheduler_calendar_test.rb
test/daemon_calendar_bootstrap_test.rb
"

for fichier in $FICHIERS_RUBY; do
  lancer "ruby -Itest $fichier (TZ du système)" "$BUNDLE" exec ruby -Itest "$fichier"
done
for fichier in $FICHIERS_RUBY; do
  lancer "ruby -Itest $fichier (TZ=Europe/Paris)" env TZ=Europe/Paris "$BUNDLE" exec ruby -Itest "$fichier"
done

for tz in UTC Europe/Paris America/Los_Angeles Pacific/Kiritimati; do
  lancer "node --test test/web/*.test.js (TZ=$tz)" env TZ="$tz" node --test test/web/*.test.js
done

echo "== RÉSUMÉ : $((ETAPES - NB_ECHECS))/$ETAPES étapes OK, $NB_ECHECS échec(s)"
if [ "$NB_ECHECS" -gt 0 ]; then
  echo "== DÉTAIL DES ÉCHECS"
  cat "$ECHECS_LIBELLES"
fi
if [ "$NB_ECHECS" -eq 0 ]; then
  echo "RÉSULTAT : OK"
  exit 0
fi
echo "RÉSULTAT : ÉCHEC"
exit 1
