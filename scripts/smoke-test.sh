#!/usr/bin/env bash
# Smoke test of the deployed (or local) Web + Public API: home page, login, basket, checkout, admin and API.
# Usage: scripts/smoke-test.sh <web-url> <api-url>
#   scripts/smoke-test.sh http://localhost:5106 http://localhost:5200
set -u
WEB="${1:?web url}"; WEB="${WEB%/}"
API="${2:?api url}"; API="${API%/}"
JAR="$(mktemp)"; FAILED=0
trap 'rm -f "$JAR"' EXIT

check() { # name, condition result (0 = pass)
  if [ "$2" -eq 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; FAILED=1; fi
}
status() { curl -s -o /dev/null -w '%{http_code}' --max-time 90 "$@"; }
token() { # extract the antiforgery token from a form page
  sed -n 's/.*name="__RequestVerificationToken"[^>]*value="\([^"]*\)".*/\1/p' | head -1
}
login() { # user, password
  local page t
  page=$(curl -s --max-time 90 -c "$JAR" -b "$JAR" "$WEB/Identity/Account/Login")
  t=$(echo "$page" | token)
  curl -s -o /dev/null -w '%{http_code}' --max-time 90 -c "$JAR" -b "$JAR" \
    --data-urlencode "Input.Email=$1" --data-urlencode "Input.Password=$2" \
    --data-urlencode "__RequestVerificationToken=$t" "$WEB/Identity/Account/Login"
}

echo "== Web: $WEB"
[ "$(status "$WEB/")" = 200 ]; check "home page 200" $?
curl -s --max-time 90 "$WEB/" | grep -q "Bot Black Sweatshirt"; check "catalog shows seeded products" $?
[ "$(status "$WEB/liveness")" = 200 ]; check "/liveness 200" $?

code=$(login demouser@microsoft.com Pass@word1)
[ "$code" = 302 ]; check "demo user login redirects (302)" $?
curl -s --max-time 90 -b "$JAR" "$WEB/" | grep -q "demouser@microsoft.com"; check "home page shows signed-in user" $?

page=$(curl -s --max-time 90 -c "$JAR" -b "$JAR" "$WEB/")
t=$(echo "$page" | token)
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 90 -c "$JAR" -b "$JAR" \
  --data-urlencode "id=2" --data-urlencode "name=x" --data-urlencode "pictureUri=x" --data-urlencode "price=19.5" \
  --data-urlencode "__RequestVerificationToken=$t" "$WEB/Basket")
[ "$code" = 302 ]; check "add to basket redirects (302)" $?
curl -s --max-time 90 -b "$JAR" "$WEB/Basket" | grep -q "esh-basket-item"; check "basket page lists the item" $?

page=$(curl -s --max-time 90 -c "$JAR" -b "$JAR" "$WEB/Basket/Checkout")
t=$(echo "$page" | token)
iid=$(echo "$page" | sed -n 's/.*name="items\[0\]\.Id"[^>]*value="\([^"]*\)".*/\1/p' | head -1)
loc=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 90 -c "$JAR" -b "$JAR" \
  --data-urlencode "items[0].Id=${iid:-0}" --data-urlencode "items[0].Quantity=1" \
  --data-urlencode "__RequestVerificationToken=$t" "$WEB/Basket/Checkout")
echo "$loc" | grep -q "Success"; check "checkout redirects to Success" $?
[ "$(status -b "$JAR" "$WEB/order/my-orders")" = 200 ]; check "my orders page 200" $?

[ "$(status "$WEB/admin")" = 200 ]; check "/admin serves the Blazor host page" $?
[ "$(status "$WEB/_framework/blazor.webassembly.js")" = 200 ]; check "Blazor WebAssembly framework served" $?

echo "== Public API: $API"
[ "$(status "$API/health")" = 200 ]; check "/health 200" $?
curl -s --max-time 90 "$API/api/catalog-items" | grep -q "Bot Black Sweatshirt"; check "catalog-items returns seeded products" $?
[ "$(status "$API/swagger/index.html")" = 200 ]; check "swagger UI 200" $?

# CORS: the admin UI runs in the browser on the Web origin and calls the API
hdr=$(curl -s -D - -o /dev/null --max-time 90 -X OPTIONS -H "Origin: $WEB" -H "Access-Control-Request-Method: POST" "$API/api/catalog-items")
echo "$hdr" | grep -qi "access-control-allow-origin: $WEB"; check "CORS allows the Web origin" $?

jwt=$(curl -s --max-time 90 -H 'Content-Type: application/json' \
  -d '{"username":"admin@microsoft.com","password":"Pass@word1"}' "$API/api/authenticate" \
  | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
[ -n "$jwt" ]; check "admin authenticates against the API (JWT)" $?
resp=$(curl -s -w '\n%{http_code}' --max-time 90 -X POST -H "Authorization: Bearer $jwt" -H 'Content-Type: application/json' \
  -d '{"name":"smoke-'"$RANDOM"'","description":"smoke","price":1,"pictureUri":"","pictureBase64":"","pictureName":"","catalogBrandId":1,"catalogTypeId":1}' "$API/api/catalog-items")
[ "$(echo "$resp" | tail -1)" = 201 ]; check "admin can create a catalog item (201)" $?
id=$(echo "$resp" | sed -n 's/.*"catalogItem":{"id":\([0-9]*\).*/\1/p' | head -1)
[ -n "$id" ] && [ "$(status -X DELETE -H "Authorization: Bearer $jwt" "$API/api/catalog-items/$id")" = 200 ]; check "admin can delete the catalog item" $?


echo; [ $FAILED -eq 0 ] && echo "ALL PASSED" || { echo "SOME CHECKS FAILED"; exit 1; }
