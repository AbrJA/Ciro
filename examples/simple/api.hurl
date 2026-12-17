### Health check
GET {{base}}/health
HTTP 200
[Asserts]
jsonpath "$.status" == "ok"
jsonpath "$.executor" == "{{expected_executor}}"

### Add one
POST {{base}}/addone
Content-Type: application/json

{
  "x": 5
}
HTTP 200
[Asserts]
jsonpath "$.x" == 6

### Shared model info
GET {{base}}/model
HTTP 200
[Asserts]
jsonpath "$.model" == "lm"
jsonpath "$.r_squared" > 0.9

### Server process id
GET {{base}}/pid
HTTP 200
[Asserts]
jsonpath "$.server_process" > 0

### Predict
POST {{base}}/predict
Content-Type: application/json

{
  "x": 10
}
HTTP 200
[Asserts]
jsonpath "$.executor" == "{{expected_executor}}"
jsonpath "$.prediction" > 30
jsonpath "$.worker" > 0

### Predict with delay
POST {{base}}/predict
Content-Type: application/json

{
  "x": 2,
  "delay": 0.1
}
HTTP 200
[Asserts]
jsonpath "$.prediction" > 5
