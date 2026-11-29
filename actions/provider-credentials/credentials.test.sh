#!/usr/bin/env bash
# Pruebas de credentials.sh:  bash actions/provider-credentials/credentials.test.sh
# Sin red ni secretos reales: claves y contraseñas de mentira.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fails=0

anthropic_key='sk-ant-FAKE-api03-0123456789abcdefghij'
openai_key='sk-proj-FAKE-0123456789abcdefghij'

# tf <contenido> → deja un main.tf del ambiente en $tmp/tf.
tf() { rm -rf "$tmp/tf"; mkdir -p "$tmp/tf"; printf '%s\n' "$1" > "$tmp/tf/main.tf"; }

# run <mode> <vars-json> <secrets-json> → env en $tmp/env, salida en $tmp/out, log en $tmp/log.
run() {
  : > "$tmp/env"; : > "$tmp/out"
  NF_ENV=development NF_DIR="$tmp/tf" NF_MODE="$1" VARS_JSON="$2" SECRETS_JSON="$3" NF_AUTH0_ID="" NF_AUTH0_SECRET="" \
    GITHUB_ENV="$tmp/env" GITHUB_OUTPUT="$tmp/out" RUNNER_TEMP="$tmp" "$here/credentials.sh" > "$tmp/log" 2>&1
}
check() { # check <name> <condición ya evaluada: 0 = bien>
  if [ "$2" -eq 0 ]; then echo "ok   - $1"; else echo "FAIL - $1"; sed 's/^/       /' "$tmp/log" "$tmp/env"; fails=$((fails + 1)); fi
}
# envvar <NAME> → el valor de NAME en $tmp/env (línea simple o bloque <<delim).
envvar() {
  awk -v n="$1" '
    d != "" { if ($0 == d) { d = ""; next } print; next }
    index($0, n "<<") == 1 { d = substr($0, length(n) + 3); next }
    index($0, n "=") == 1 { print substr($0, length(n) + 2) }' "$tmp/env"
}

versions='{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":2},\"openai\":{\"version\":1}}"}'
both_keys="{\"AI_API_KEY_ANTHROPIC\":\"$anthropic_key\",\"AI_API_KEY_OPENAI\":\"$openai_key\",\"OTHER\":\"x\"}"

# --- Sin var.ai_api_keys no hace nada -------------------------------------
tf 'resource "aws_s3_bucket" "b" {}'
run apply "$versions" "$both_keys"; rc=$?
{ [ $rc -eq 0 ] && [ ! -s "$tmp/env" ] && grep -qx 'plan-args=' "$tmp/out"; }
check "sin var.ai_api_keys no exporta nada" $?

# --- apply: versiones y claves ---------------------------------------------
tf 'locals {
  k = lookup(var.ai_api_keys, "anthropic", "")
  v = lookup(var.ai_key_versions, "anthropic", 0)
}'
run apply "$versions" "$both_keys"; rc=$?
{ [ $rc -eq 0 ] &&
  [ "$(envvar TF_VAR_ai_key_versions)" = '{"anthropic":2,"openai":1}' ] &&
  [ "$(envvar TF_VAR_ai_api_keys | jq -c .)" = "{\"anthropic\":\"$anthropic_key\",\"openai\":\"$openai_key\"}" ] &&
  grep -qx "::add-mask::$anthropic_key" "$tmp/log" && grep -qx "::add-mask::$openai_key" "$tmp/log" &&
  grep -q 'TF_VAR_ai_api_keys<<NF_EOF_' "$tmp/env" &&
  [ "$(grep -c "$anthropic_key" "$tmp/log")" -eq 1 ]; }
check "apply exporta TF_VAR_ai_key_versions y la efímera TF_VAR_ai_api_keys, enmascaradas" $?

# --- plan de PR: sin secretos, solo versiones -------------------------------
run plan "$versions" '{}'; rc=$?
{ [ $rc -eq 0 ] && [ "$(envvar TF_VAR_ai_key_versions)" = '{"anthropic":2,"openai":1}' ] &&
  ! grep -q 'TF_VAR_ai_api_keys' "$tmp/env" && grep -q '::notice::Un PR no ve las claves de API' "$tmp/log"; }
check "un plan sin secretos no exporta las claves y lo avisa" $?

# --- apply sin el secreto: falla ------------------------------------------
run apply "$versions" "{\"AI_API_KEY_ANTHROPIC\":\"$anthropic_key\"}"; rc=$?
{ [ $rc -ne 0 ] && grep -q '::error::Faltan los secretos AI_API_KEY_OPENAI del environment development' "$tmp/log" &&
  grep -q 'Claves de API de modelos' "$tmp/nf-error.txt" && ! grep -q 'TF_VAR_ai_api_keys' "$tmp/env"; }
check "apply sin un secreto con versión falla con el motivo" $?

# --- proveedor nombrado sin versión: falla en plan y en apply ---------------
tf 'locals { k = var.ai_api_keys["openai"] }'
for mode in plan apply; do
  run "$mode" '{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":1}}"}' '{}'; rc=$?
  { [ $rc -ne 0 ] && grep -q '::error::Falta la clave de API de OpenAI de development (variable NF_AI_KEYS_DEVELOPMENT)' "$tmp/log"; }
  check "$mode: un proveedor que el ambiente usa sin versión falla" $?
done
run plan '{}' '{}'; rc=$?
{ [ $rc -ne 0 ] && grep -q 'Falta la clave de API de OpenAI' "$tmp/log"; }
check "sin la variable NF_AI_KEYS_<ENV> falla si el ambiente nombra el proveedor" $?

# --- solo el proveedor con versión ----------------------------------------
tf 'module "m" { keys = var.ai_api_keys }'
run apply '{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":5}}"}' "$both_keys"; rc=$?
{ [ $rc -eq 0 ] && [ "$(envvar TF_VAR_ai_key_versions)" = '{"anthropic":5}' ] &&
  [ "$(envvar TF_VAR_ai_api_keys | jq -c .)" = "{\"anthropic\":\"$anthropic_key\"}" ]; }
check "el mapa entero: exporta solo los proveedores con versión" $?
run apply '{}' '{}'; rc=$?
{ [ $rc -eq 0 ] && [ "$(envvar TF_VAR_ai_key_versions)" = '{}' ] && [ "$(envvar TF_VAR_ai_api_keys)" = '{}' ]; }
check "sin versiones ni proveedores nombrados exporta mapas vacíos" $?

# --- valores rotos ---------------------------------------------------------
refuse() { # refuse <name> <vars> <secrets>
  run apply "$2" "$3"; rc=$?
  { [ $rc -ne 0 ] && grep -q '::error::' "$tmp/log" && ! grep -q 'TF_VAR_ai_api_keys' "$tmp/env" && ! grep -q 'sk-' "$tmp/nf-error.txt"; }
  check "se rechaza: $1" $?
}
refuse "la variable no es JSON" '{"NF_AI_KEYS_DEVELOPMENT":"oops"}' '{}'
refuse "una versión que no es entera" '{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":1.5}}"}' "$both_keys"
refuse "una versión 0" '{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":0}}"}' "$both_keys"
refuse "una clave con espacio" '{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":1}}"}' '{"AI_API_KEY_ANTHROPIC":"sk-ant bad key 0123456789"}'
refuse "una clave con salto de línea" '{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":1}}"}' '{"AI_API_KEY_ANTHROPIC":"sk-ant-0123456789\nTF_VAR_x=1"}'
refuse "una clave no ASCII" '{"NF_AI_KEYS_DEVELOPMENT":"{\"anthropic\":{\"version\":1}}"}' '{"AI_API_KEY_ANTHROPIC":"sk-ant-0123456789ñ"}'

# --- Auth0 y Supabase siguen igual ----------------------------------------
tf 'terraform { required_providers { auth0 = { source = "auth0/auth0" } } }
locals { p = lookup(var.supabase_passwords, "app-db", "") }
resource "x" "y" { a = var.supabase["app-db"] }'
sb='{"NF_AUTH0_DOMAIN_DEVELOPMENT":"dev.us.auth0.com","NF_SUPABASE_DEVELOPMENT_APP_DB":"{\"host\":\"aws-0-us-east-1.pooler.supabase.com\",\"projectRef\":\"abcdefghijklmnopqrst\",\"database\":\"postgres\",\"passwordVersion\":7}"}'
run plan "$sb" '{}'; rc=$?
{ [ $rc -eq 0 ] && grep -qx 'plan-args=-refresh=false' "$tmp/out" && [ "$(envvar AUTH0_DOMAIN)" = dev.us.auth0.com ] &&
  [ "$(envvar AUTH0_CLIENT_ID)" = nanoflow-pr-plan ] &&
  [ "$(envvar TF_VAR_supabase)" = '{"app-db":{"host":"aws-0-us-east-1.pooler.supabase.com","projectRef":"abcdefghijklmnopqrst","database":"postgres","passwordVersion":7}}' ] &&
  ! grep -q 'TF_VAR_supabase_passwords\|TF_VAR_ai_' "$tmp/env"; }
check "Auth0 y Supabase en un plan de PR, como antes" $?
run apply "$sb" '{"SUPABASE_DB_PASSWORD_APP_DB":"FAKE-pw"}'; rc=$?
{ [ $rc -ne 0 ] && grep -q 'Faltan los secretos AUTH0_CLIENT_ID y AUTH0_CLIENT_SECRET' "$tmp/log"; }
check "apply sin el client de Auth0 falla, como antes" $?

echo
if [ "$fails" -gt 0 ]; then echo "$fails prueba(s) fallaron"; exit 1; fi
echo "todas las pruebas pasaron"
