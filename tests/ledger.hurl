GET {{base}}/ui
HTTP 200
[Asserts]
header "Content-Type" contains "text/html"
body contains "/ui/app.js"

GET {{base}}/ui/app.js
HTTP 200
[Asserts]
header "Content-Type" contains "text/javascript"
header "X-Content-Type-Options" == "nosniff"

GET {{base}}/ui/history/42
Accept: text/html,application/xhtml+xml
HTTP 200
[Asserts]
body contains "/ui/app.js"

GET {{base}}/ui/history/42
Accept: application/json
HTTP 404

GET {{base}}/ui/missing.css
Accept: text/html
HTTP 404

POST {{base}}/ui
HTTP 404

GET {{base}}/_agent/ops
Accept: text/html
HTTP 200
[Asserts]
header "Content-Type" contains "application/json"
