#!/usr/bin/env bash
set -Eeuo pipefail

# ProtonPlus upstream: public Releases API only (not the Tags API).
readonly UPSTREAM_RELEASES_API="https://api.github.com/repos/Vysp3r/ProtonPlus/releases"
readonly STATE_PATH=".github/protonplus-last-release"
readonly API_ROOT="https://api.github.com"
readonly TELEGRAM_MAX_BODY_CHARS=2800

log_error() {
  printf '::error::%s\n' "$1" >&2
}

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    log_error "Falta el comando requerido en ubuntu-latest: $1"
    exit 1
  fi
}

require_command curl
require_command jq
require_command base64
require_command date

: "${GITHUB_TOKEN:?GITHUB_TOKEN no está disponible.}"
: "${TELEGRAM_BOT_TOKEN:?Falta el Secret TELEGRAM_BOT_TOKEN.}"
: "${TELEGRAM_CHAT_ID:?Falta el Secret TELEGRAM_CHAT_ID.}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY no está definido.}"
: "${STATE_BRANCH:?No se pudo determinar la rama principal.}"

# GITHUB_TOKEN solo se usa para leer/escribir el archivo de estado
# del repositorio monitor.
# No se envía al repositorio ProtonPlus: ese repositorio es público
# y el token automático de Actions está limitado al repositorio
# que ejecuta este workflow.
github_api_get() {
  curl --silent --show-error --fail-with-body \
    --retry 3 --retry-delay 1 --retry-all-errors \
    --connect-timeout 10 --max-time 45 \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$1"
}

# Lee el SHA y el contenido actual del archivo de estado
# mediante la Contents API.
encoded_branch="$(jq -rn --arg branch "$STATE_BRANCH" '$branch | @uri')"
state_url="${API_ROOT}/repos/${GITHUB_REPOSITORY}/contents/${STATE_PATH}?ref=${encoded_branch}"

if ! state_response="$(github_api_get "$state_url")"; then
  log_error "No se pudo leer ${STATE_PATH}. Verificá contents: write/read y la rama principal."
  exit 1
fi

if ! jq -e '
  type == "object" and
  .type == "file" and
  (.sha | type == "string") and
  (.content | type == "string")
' <<< "$state_response" >/dev/null; then
  log_error "La API no devolvió un archivo de estado válido en ${STATE_PATH}."
  exit 1
fi

state_sha="$(jq -er '.sha' <<< "$state_response")"
state_b64="$(jq -er '.content' <<< "$state_response" | tr -d '\r\n')"

if ! state_text="$(printf '%s' "$state_b64" | base64 --decode)"; then
  log_error "No se pudo decodificar el archivo de estado."
  exit 1
fi

normalized_state="$(printf '%s' "$state_text" | tr -d '\r')"
last_notified_tag="$(printf '%s' "$normalized_state" | sed -n '1p')"
remaining_state=""

if [[ "$normalized_state" == *$'\n'* ]]; then
  remaining_state="${normalized_state#*$'\n'}"
fi

if [[ -z "$last_notified_tag" || "$last_notified_tag" == *[[:space:]]* || -n "$remaining_state" ]]; then
  log_error "El archivo ${STATE_PATH} está vacío o no contiene exactamente un tag válido. No se enviará nada."
  exit 1
fi

printf 'Último tag confirmado en el estado: %s\n' "$last_notified_tag"

# La API pública de Releases no necesita autenticación.
# Se pagina hasta el final para localizar el tag guardado,
# incluso si hay más de 100 releases.
releases_file="$(mktemp)"
trap 'rm -f "$releases_file"' EXIT
page=1

while :; do
  releases_url="${UPSTREAM_RELEASES_API}?per_page=100&page=${page}"

  if ! page_json="$(curl --silent --show-error --fail-with-body \
      --retry 3 --retry-delay 1 --retry-all-errors \
      --connect-timeout 10 --max-time 45 \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      "$releases_url")"; then
    log_error "No se pudo consultar la página ${page} de las Releases oficiales de ProtonPlus."
    exit 1
  fi

  if ! jq -e 'type == "array"' <<< "$page_json" >/dev/null; then
    log_error "La API de ProtonPlus devolvió una respuesta inesperada en la página ${page}."
    exit 1
  fi

  page_count="$(jq 'length' <<< "$page_json")"

  if (( page_count == 0 )); then
    break
  fi

  jq -c '.[] | select(type == "object")' <<< "$page_json" >> "$releases_file"

  if (( page_count < 100 )); then
    break
  fi

  page=$((page + 1))
done

if [[ ! -s "$releases_file" ]]; then
  log_error "La API no devolvió ninguna Release. Se conserva el estado y no se envía nada."
  exit 1
fi

# Ordena por fecha de publicación ascendente.
# Usa el tag guardado como punto de referencia dentro
# del historial real de Releases.
sorted_releases="$(jq -s '
  sort_by([
    (.published_at // .created_at // ""),
    (.created_at // ""),
    (.tag_name // "")
  ])
' "$releases_file")"

# Falla de forma segura si el marcador desapareció o
# no está en el historial.
# No interpreta ese caso como una instalación nueva.
if ! jq -e --arg marker "$last_notified_tag" \
  'any(.[]; .tag_name == $marker)' <<< "$sorted_releases" >/dev/null; then
  log_error "El tag guardado '${last_notified_tag}' no aparece en ninguna página de Releases. No se enviarán mensajes ni se modificará el estado. Revisá el marcador manualmente."
  exit 1
fi

# Solo Releases posteriores al marcador, publicadas
# y no prerelease/draft.
# También filtra palabras habituales de versiones beta,
# alpha, RC, preview, nightly, dev y snapshot.
mapfile -t new_stable_releases < <(
  jq -c --arg marker "$last_notified_tag" '
    (map(.tag_name) | index($marker)) as $marker_index
    | .[($marker_index + 1):]
    | .[]
    | select(.draft == false and .prerelease == false)
    | select((.published_at // "") != "")
    | select(
        [(.tag_name // ""), (.name // "")]
        | join(" ")
        | ascii_downcase
        | test("(^|[[:space:]_.+-])(alpha|beta|rc|pre|preview|nightly|dev|snapshot)([[:space:]_.+-]|[0-9]|$)")
        | not
      )
  ' <<< "$sorted_releases"
)

if (( ${#new_stable_releases[@]} == 0 )); then
  echo "No hay nuevas Releases estables de ProtonPlus. No se envía ningún mensaje y el estado no cambia."
  exit 0
fi

printf 'Se encontraron %s nueva(s) Release(s) estable(s). Se procesarán de la más antigua a la más reciente.\n' "${#new_stable_releases[@]}"

save_state() {
  local new_tag="$1"
  local content_b64
  local payload
  local put_response
  local state_url_without_query="${API_ROOT}/repos/${GITHUB_REPOSITORY}/contents/${STATE_PATH}"

  content_b64="$(printf '%s\n' "$new_tag" | base64 -w 0)"

  payload="$(jq -n \
    --arg message "chore: record notified ProtonPlus release ${new_tag}" \
    --arg content "$content_b64" \
    --arg sha "$state_sha" \
    --arg branch "$STATE_BRANCH" \
    '{message: $message, content: $content, sha: $sha, branch: $branch}')"

  # Una escritura por Release confirmada:
  # si una posterior falla, el próximo run retoma
  # desde la última versión cuyo envío fue confirmado.
  if ! put_response="$(curl --silent --show-error --fail-with-body \
      --connect-timeout 10 --max-time 45 \
      --request PUT \
      -H "Authorization: Bearer ${GITHUB_TOKEN}" \
      -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' \
      -H 'Content-Type: application/json' \
      --data "$payload" \
      "$state_url_without_query")"; then
    log_error "Telegram confirmó ${new_tag}, pero GitHub no pudo guardar el nuevo estado. El siguiente intento podría repetir ese mensaje."
    exit 1
  fi

  if ! jq -e '
    type == "object" and
    (.content.sha | type == "string") and
    (.commit.sha | type == "string")
  ' <<< "$put_response" >/dev/null; then
    log_error "GitHub no confirmó el commit del estado para ${new_tag}."
    exit 1
  fi

  state_sha="$(jq -er '.content.sha' <<< "$put_response")"
  last_notified_tag="$new_tag"

  printf 'Estado actualizado en GitHub: %s\n' "$last_notified_tag"
}

for release in "${new_stable_releases[@]}"; do
  tag="$(jq -er '.tag_name | strings' <<< "$release")"
  name="$(jq -r '.name // .tag_name' <<< "$release")"
  published_at="$(jq -r '.published_at // "Fecha no disponible"' <<< "$release")"
  release_url="$(jq -r '.html_url // empty' <<< "$release")"
  changelog="$(jq -r '.body // empty' <<< "$release")"

  if [[ -z "$release_url" || "$release_url" != https://github.com/Vysp3r/ProtonPlus/releases/* ]]; then
    log_error "La Release ${tag} no contiene un enlace oficial válido. Se detiene sin avanzar el estado."
    exit 1
  fi

  if [[ -z "$changelog" ]]; then
    changelog="La Release no incluye una descripción o changelog."
  elif (( ${#changelog} > TELEGRAM_MAX_BODY_CHARS )); then
    changelog="${changelog:0:TELEGRAM_MAX_BODY_CHARS}"$'\n\n[Changelog recortado; abrí el enlace oficial para leerlo completo.]'
  fi

  if [[ "$published_at" != "Fecha no disponible" ]] && \
     formatted_date="$(date -u -d "$published_at" '+%Y-%m-%d %H:%M UTC' 2>/dev/null)"; then
    published_at="$formatted_date"
  fi

  message="$(printf '🚀 Nueva versión estable de ProtonPlus\n\nNombre: %s\nTag: %s\nPublicación: %s\n\nCambios:\n%s\n\nRelease oficial: %s' \
    "$name" "$tag" "$published_at" "$changelog" "$release_url")"

  telegram_url="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage"

  if ! telegram_response="$(curl --silent --show-error --fail-with-body \
      --connect-timeout 10 --max-time 45 \
      --request POST \
      --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
      --data-urlencode "text=${message}" \
      "$telegram_url")"; then
    log_error "No se pudo completar el envío de ${tag} a Telegram. El estado no avanzará para esta Release."
    exit 1
  fi

  if ! jq -e '
    type == "object" and
    .ok == true and
    (.result.message_id | type == "number")
  ' <<< "$telegram_response" >/dev/null; then
    log_error "Telegram no devolvió ok=true y un message_id para ${tag}. El estado no avanzará para esta Release."
    exit 1
  fi

  echo "Telegram confirmó el mensaje de ${tag}."

  save_state "$tag"
done

echo "Proceso finalizado: todas las Releases nuevas estables fueron notificadas y registradas."
