#!/bin/bash
# Essai : tests de test/app/torrent_search_test.rb (stubs Cache::TORRENT_FAILED_STATUS,
# Numeric#days, teardown qui signale les erreurs avalées). Lançable sans fusion :
#   planificateur_chantier(action="essai", ref="tests-torrent-search")
# Ne modifie rien de persistant : le contrôle 4 restaure dependency_stubs.rb (trap).
# N'accède pas au réseau, ne touche ni à la base, ni aux trackers, ni aux templates.
set -u

cd "$(dirname "$0")/../.." || { echo "ERREUR : racine du clone introuvable" >&2; exit 1; }
RACINE="$(pwd)"
if [ ! -f "$RACINE/librarian.rb" ] || [ ! -f "$RACINE/Gemfile" ] || [ ! -d "$RACINE/test" ]; then
  echo "ERREUR : $RACINE n'est pas un clone de media_librarian : essai refusé" >&2
  exit 1
fi
cd "$RACINE" || exit 1

# Résolution de bundle : identique à serveur/apres-fusion.sh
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

lancer() {
  # lancer <libellé> <commande...> : affiche, exécute, compte les échecs
  local libelle="$1"; shift
  ETAPES=$((ETAPES + 1))
  echo "== $libelle"
  "$@"
  local statut=$?
  if [ "$statut" -eq 0 ]; then
    echo "== OK : $libelle"
  else
    echo "== ÉCHEC ($statut) : $libelle"
    NB_ECHECS=$((NB_ECHECS + 1))
  fi
  return 0
}

FICHIER=test/app/torrent_search_test.rb

# 1. Les 5 tests ciblés, un par un
for nom in \
  test_download_resets_attempts_when_replacing_failed_row \
  test_promote_ready_downloads_does_not_treat_failed_rows_as_active \
  test_promote_ready_downloads_still_removes_pending_when_sibling_is_active \
  test_promote_ready_downloads_grabs_a_single_release_per_media \
  test_check_status_expires_old_paused_torrent_from_created_at
do
  lancer "test ciblé : $nom" "$BUNDLE" exec ruby -Itest "$FICHIER" -n "$nom"
done

# 2. Le fichier seul, graines fixes et ordre par défaut
lancer "fichier seul, --seed 1" "$BUNDLE" exec ruby -Itest "$FICHIER" --seed 1
lancer "fichier seul, --seed 2" "$BUNDLE" exec ruby -Itest "$FICHIER" --seed 2
lancer "fichier seul, sans graine" "$BUNDLE" exec ruby -Itest "$FICHIER"

# 3. Fichiers voisins qui partagent le faux Cache, dans les deux ordres, un processus
VOISINS=(
  test/lib/cache_object_pack_test.rb
  test/scripts/fix_torznab_links_script_test.rb
  test/app/movie_test.rb
  test/app/torrent_search_test.rb
)
INVERSES=()
for ((i=${#VOISINS[@]}-1; i>=0; i--)); do INVERSES+=("${VOISINS[$i]}"); done

CHARGEUR='ARGV.each { |f| require File.expand_path(f) }'
lancer "voisins, ordre direct" "$BUNDLE" exec ruby -Itest -e "$CHARGEUR" "${VOISINS[@]}"
lancer "voisins, ordre inversé" "$BUNDLE" exec ruby -Itest -e "$CHARGEUR" "${INVERSES[@]}"

# 4. Le teardown doit nommer l'erreur avalée quand la constante manque.
# Copie de sauvegarde, restauration par trap même en cas d'échec ou d'interruption.
STUBS=test/support/dependency_stubs.rb
SAUVEGARDE="$(mktemp /tmp/dependency_stubs.XXXXXX.rb)"
cp "$STUBS" "$SAUVEGARDE"
restaurer() {
  cp "$SAUVEGARDE" "$RACINE/$STUBS"
  rm -f "$SAUVEGARDE"
}
trap restaurer EXIT INT TERM

sed -i '/TORRENT_FAILED_STATUS = 6/d' "$RACINE/$STUBS"
SORTIE_CONTROLE="$("$BUNDLE" exec ruby -Itest "$FICHIER" 2>&1)"
STATUT_CONTROLE=$?
printf '%s\n' "$SORTIE_CONTROLE" | tail -n 40
ETAPES=$((ETAPES + 1))
if [ "$STATUT_CONTROLE" -ne 0 ] \
   && printf '%s' "$SORTIE_CONTROLE" | grep -q "erreur avalée" \
   && printf '%s' "$SORTIE_CONTROLE" | grep -q "TORRENT_FAILED_STATUS"; then
  echo "== OK : contrôle teardown (erreur avalée nommée, code $STATUT_CONTROLE)"
else
  echo "== ÉCHEC : contrôle teardown (attendu : échec avec « erreur avalée » et « TORRENT_FAILED_STATUS »)"
  NB_ECHECS=$((NB_ECHECS + 1))
fi

restaurer
trap - EXIT INT TERM
if git diff --exit-code -- "$STUBS" >/dev/null; then
  echo "== dependency_stubs.rb intact (git diff vide)"
else
  echo "== ÉCHEC : dependency_stubs.rb modifié après restauration"
  NB_ECHECS=$((NB_ECHECS + 1))
fi

echo "== RÉSUMÉ : $((ETAPES - NB_ECHECS))/$ETAPES étapes OK, $NB_ECHECS échec(s)"
if [ "$NB_ECHECS" -eq 0 ]; then
  echo "RÉSULTAT : OK"
  exit 0
fi
echo "RÉSULTAT : ÉCHEC"
exit 1
