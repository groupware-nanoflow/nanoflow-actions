#!/usr/bin/env bash
# Ver action.yml. Nunca imprime un secreto: solo nombres y si están.
set -euo pipefail

# fail deja el motivo en el log y en el archivo del job que report-plan y
# report-deployment envían a NanoFlow (lo que la consola muestra).
fail() {
  echo "::error::$1"
  printf '%s' "$1" > "${RUNNER_TEMP:-/tmp}/nf-error.txt"
  exit 1
}

env_upper=$(printf '%s' "$NF_ENV" | tr '[:lower:]-' '[:upper:]_')
args=""

# auth0: dominio de la variable de repo y client M2M de los secretos del
# environment (doc 11 §18).
auth0() {
  local key domain
  key="NF_AUTH0_DOMAIN_${env_upper}"
  domain=$(jq -r --arg k "$key" '.[$k] // "" | if type == "string" then . else "" end' <<< "${VARS_JSON:-"{}"}")
  if [ -z "$domain" ]; then
    fail "Faltan las credenciales de Auth0 de ${NF_ENV} (variable ${key}): cárgalas en NanoFlow → Infraestructura → ${NF_ENV} → Identidad."
  fi
  if ! [[ "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
    fail "${key} no es un dominio válido."
  fi
  {
    echo "AUTH0_DOMAIN=${domain}"
    echo "TF_VAR_auth0_domain=${domain}"
  } >> "$GITHUB_ENV"

  valid() { [ "${#1}" -le 512 ] && [[ "$1" =~ ^[A-Za-z0-9._~-]+$ ]]; }
  if [ -n "${NF_AUTH0_ID:-}" ] && [ -n "${NF_AUTH0_SECRET:-}" ]; then
    if ! valid "$NF_AUTH0_ID" || ! valid "$NF_AUTH0_SECRET"; then
      fail "AUTH0_CLIENT_ID o AUTH0_CLIENT_SECRET de ${NF_ENV} tienen caracteres no válidos: vuelve a cargarlos en NanoFlow."
    fi
    echo "::add-mask::${NF_AUTH0_SECRET}"
    {
      echo "AUTH0_CLIENT_ID=${NF_AUTH0_ID}"
      echo "AUTH0_CLIENT_SECRET=${NF_AUTH0_SECRET}"
    } >> "$GITHUB_ENV"
    echo "Auth0 ${domain}: credenciales del environment ${NF_ENV}."
    return 0
  fi

  if [ "$NF_MODE" != "plan" ]; then
    fail "Faltan los secretos AUTH0_CLIENT_ID y AUTH0_CLIENT_SECRET del environment ${NF_ENV}: cárgalos en NanoFlow → Infraestructura → ${NF_ENV} → Identidad."
  fi
  # El provider no llama a Auth0 hasta que lo necesita: con -refresh=false el
  # plan compara la configuración con el estado sin pedir un token.
  {
    echo "AUTH0_CLIENT_ID=nanoflow-pr-plan"
    echo "AUTH0_CLIENT_SECRET=nanoflow-pr-plan"
  } >> "$GITHUB_ENV"
  args="-refresh=false"
  echo "::notice::Plan sin refresh: un PR no ve las credenciales de Auth0 de ${NF_ENV}. El apply vuelve a planear con refresh y el drift diario detecta cambios hechos fuera de Terraform."
}

# supabase: por cada base que el ambiente referencia como var.supabase["<base>"]
# (doc 11 §19), el proyecto de la variable de repo NF_SUPABASE_<AMBIENTE>_<BASE>
# y la contraseña del secreto SUPABASE_DB_PASSWORD_<BASE> del environment.
supabase() {
  local names name suffix key conn projects='{}' passwords='{}' pw missing="" delim
  names=$( { grep -ho 'var\.supabase\["[a-z][a-z0-9-]*"\]' "$NF_DIR"/*.tf || true; } | sed 's/.*\["\(.*\)"\]/\1/' | LC_ALL=C sort -u)
  for name in $names; do
    suffix=$(printf '%s' "$name" | tr '[:lower:]-' '[:upper:]_')
    key="NF_SUPABASE_${env_upper}_${suffix}"
    conn=$(jq -c --arg k "$key" '.[$k] // "" | if type == "string" then (try fromjson catch null) else null end' <<< "${VARS_JSON:-"{}"}")
    if [ "$conn" = "null" ]; then
      fail "Falta la conexión a Supabase de la base ${name} en ${NF_ENV} (variable ${key}): cárgala en NanoFlow → Infraestructura → ${NF_ENV} → Datos."
    fi
    if ! jq -e '(.host | type == "string" and test("^[a-z0-9.-]+\\.pooler\\.supabase\\.com$")) and
                (.projectRef | type == "string" and test("^[a-z]{20}$")) and
                (.database | type == "string" and test("^[A-Za-z0-9_-]{1,63}$")) and
                (.passwordVersion | type == "number" and . >= 0 and . == floor)' <<< "$conn" >/dev/null; then
      fail "${key} no tiene la forma {host, projectRef, database, passwordVersion}: vuelve a cargar la conexión en NanoFlow."
    fi
    projects=$(jq -c --arg n "$name" --argjson c "$conn" '. + {($n): {host: $c.host, projectRef: $c.projectRef, database: $c.database, passwordVersion: $c.passwordVersion}}' <<< "$projects")

    pw=$(jq -r --arg k "SUPABASE_DB_PASSWORD_${suffix}" '.[$k] // "" | if type == "string" then . else "" end' <<< "${SECRETS_JSON:-"{}"}")
    if [ -z "$pw" ]; then
      missing="${missing} SUPABASE_DB_PASSWORD_${suffix}"
      continue
    fi
    if [ "${#pw}" -gt 256 ] || [[ "$pw" == *[[:cntrl:]]* ]]; then
      fail "SUPABASE_DB_PASSWORD_${suffix} de ${NF_ENV} no es válida: vuelve a cargarla en NanoFlow."
    fi
    echo "::add-mask::${pw}"
    passwords=$(jq -c --arg n "$name" --arg p "$pw" '. + {($n): $p}' <<< "$passwords")
    echo "Supabase ${name}: proyecto $(jq -r '.projectRef' <<< "$conn") del environment ${NF_ENV}."
  done
  [ -n "$names" ] || return 0

  echo "TF_VAR_supabase=${projects}" >> "$GITHUB_ENV"
  if [ -n "$missing" ]; then
    if [ "$NF_MODE" != "plan" ]; then
      fail "Faltan los secretos${missing} del environment ${NF_ENV}: carga la contraseña en NanoFlow → Infraestructura → ${NF_ENV} → Datos."
    fi
    # La contraseña solo va a un atributo de solo escritura: el plan no la necesita.
    echo "::notice::Un PR no ve las contraseñas de Supabase de ${NF_ENV}: el plan no las escribe y el apply las toma del environment."
    return 0
  fi
  # Variable efímera de Terraform. Delimitador aleatorio: el JSON va en una
  # línea, pero así una contraseña nunca puede cerrar el bloque.
  delim="NF_EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  { echo "TF_VAR_supabase_passwords<<${delim}"; echo "$passwords"; echo "$delim"; } >> "$GITHUB_ENV"
}

# ai_keys: claves de API de los modelos que el ambiente llama directo
# (ai[].provider anthropic_api / openai_api, doc 59 §16.4 de la consola). Las
# versiones salen de la variable de repo NF_AI_KEYS_<AMBIENTE>
# ({"anthropic":{"version":N},…}) y van en TF_VAR_ai_key_versions como
# {"anthropic":N,…}; las claves, de los secretos AI_API_KEY_<PROVEEDOR> del
# environment, en la variable efímera TF_VAR_ai_api_keys ({"anthropic":"…"}).
# Un PR no ve los secretos: su plan no las escribe.
ai_keys() {
  local key raw versions='{}' providers p upper label k keys='{}' missing="" delim
  key="NF_AI_KEYS_${env_upper}"
  # absent = la variable no está; un valor que no es JSON cuenta como roto.
  raw=$(jq -c --arg k "$key" 'if has($k) then (.[$k] | if type == "string" then (try fromjson catch false) else false end) else "absent" end' <<< "${VARS_JSON:-"{}"}")
  if [ "$raw" != '"absent"' ]; then
    if ! jq -e 'type == "object" and all(.[]; type == "object" and (.version | type == "number" and . >= 1 and . == floor))' <<< "$raw" >/dev/null; then
      fail "${key} no tiene la forma {\"<proveedor>\": {\"version\": N}}: vuelve a cargar la clave en NanoFlow → Infraestructura → ${NF_ENV} → Claves de API de modelos."
    fi
    versions=$(jq -c 'with_entries(select(.key == "anthropic" or .key == "openai") | .value = .value.version)' <<< "$raw")
  fi

  # Proveedores que el ambiente nombra junto a var.ai_api_keys o
  # var.ai_key_versions (lookup(var.ai_api_keys, "anthropic", ""),
  # var.ai_api_keys["openai"], …) más los que ya tienen versión.
  providers=$( {
    { grep -h 'var\.ai_api_keys\|var\.ai_key_versions' "$NF_DIR"/*.tf || true; } |
      { grep -o '"anthropic"\|"openai"\|\.anthropic\|\.openai' || true; } | tr -d '".'
    jq -r 'keys[]' <<< "$versions"
  } | LC_ALL=C sort -u)

  for p in $providers; do
    upper=$(printf '%s' "$p" | tr '[:lower:]' '[:upper:]')
    label="Anthropic"; [ "$p" = "openai" ] && label="OpenAI"
    if [ "$(jq -r --arg p "$p" 'has($p)' <<< "$versions")" != "true" ]; then
      fail "Falta la clave de API de ${label} de ${NF_ENV} (variable ${key}): cárgala en NanoFlow → Infraestructura → ${NF_ENV} → Claves de API de modelos."
    fi
    k=$(jq -r --arg k "AI_API_KEY_${upper}" '.[$k] // "" | if type == "string" then . else "" end' <<< "${SECRETS_JSON:-"{}"}")
    if [ -z "$k" ]; then
      missing="${missing} AI_API_KEY_${upper}"
      continue
    fi
    # ASCII imprimible sin espacios (como lo valida NanoFlow al cargarla).
    if [ "${#k}" -gt 1024 ] || [[ "$k" == *[![:graph:]]* ]] || printf '%s' "$k" | LC_ALL=C grep -q '[^!-~]'; then
      fail "AI_API_KEY_${upper} de ${NF_ENV} no es válida: vuelve a cargarla en NanoFlow."
    fi
    echo "::add-mask::${k}"
    # La clave va a jq por el entorno, no como argumento (ps lo mostraría).
    keys=$(NF_AI_KEY="$k" jq -c --arg p "$p" '. + {($p): env.NF_AI_KEY}' <<< "$keys")
    echo "Clave de API de ${label}: versión $(jq -r --arg p "$p" '.[$p]' <<< "$versions") del environment ${NF_ENV}."
  done

  echo "TF_VAR_ai_key_versions=${versions}" >> "$GITHUB_ENV"
  if [ -n "$missing" ]; then
    if [ "$NF_MODE" != "plan" ]; then
      fail "Faltan los secretos${missing} del environment ${NF_ENV}: carga la clave en NanoFlow → Infraestructura → ${NF_ENV} → Claves de API de modelos."
    fi
    # La clave solo va a un atributo de solo escritura: el plan no la necesita.
    echo "::notice::Un PR no ve las claves de API de modelos de ${NF_ENV}: el plan no las escribe y el apply las toma del environment."
    return 0
  fi
  # Variable efímera de Terraform, con delimitador aleatorio como las
  # contraseñas de Supabase.
  delim="NF_EOF_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  { echo "TF_VAR_ai_api_keys<<${delim}"; echo "$keys"; echo "$delim"; } >> "$GITHUB_ENV"
}

if grep -qs '"auth0/auth0"' "$NF_DIR"/*.tf; then
  auth0
fi
if grep -qs 'var\.supabase\[' "$NF_DIR"/*.tf; then
  supabase
fi
if grep -qs 'var\.ai_api_keys\|var\.ai_key_versions' "$NF_DIR"/*.tf; then
  ai_keys
fi
echo "plan-args=${args}" >> "$GITHUB_OUTPUT"
