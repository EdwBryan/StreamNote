# Cómputo: una Lambda por dominio, como en el diagrama. Todas usan el mismo paquete del
# backend; lo que cambia es qué rutas les manda API Gateway, qué cola leen y su rol.

variable "prefix" {
  type = string
}

variable "bundle_dir" {
  description = "Carpeta con dist/lambda/index.mjs (npm run build:lambda en backend/)"
  type        = string
}

variable "environment" {
  description = "Variables de entorno comunes a todas las funciones"
  type        = map(string)
}

variable "queue_arns" {
  type = map(string)
}

variable "event_bus_arn" {
  type = string
}

variable "bucket_arn" {
  type = string
}

variable "table_arn" {
  type = string
}

variable "db_cluster_arn" {
  type = string
}

variable "db_secret_arn" {
  type = string
}

variable "scheduler_role_arn" {
  type = string
}

variable "web_origins" {
  type = list(string)
}

variable "jwt_issuer" {
  description = "Emisor de los tokens de Cognito. Vacío = sin authorizer (auth_mode local)"
  type        = string
  default     = ""
}

variable "jwt_audience" {
  description = "Client ID de Cognito que acepta el authorizer"
  type        = list(string)
  default     = []
}

variable "social_table_arn" {
  description = "Tabla social: comentarios, reacciones, suscripciones push y conexiones WebSocket"
  type        = string
}

variable "vapid_parameter_arns" {
  description = "ARN de las llaves VAPID en Parameter Store (Web Push). Vacío = sin Web Push"
  type        = list(string)
  default     = []
}

variable "stage" {
  type = string
}

variable "video" {
  description = "Amazon IVS: grabación, ARN de canales, claves y salas, y llaves de firma en Parameter Store"
  type = object({
    recording_configuration_arn = string
    arn_canales                 = string
    arn_claves                  = string
    arn_salas                   = string
    parameter_arns              = list(string)
  })
}

data "archive_file" "bundle" {
  type        = "zip"
  source_dir  = var.bundle_dir
  output_path = "${path.module}/.build/${var.prefix}-lambda.zip"
}

data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

locals {
  # Permisos que puede pedir cada dominio (mínimo privilegio: cada uno apunta a un recurso concreto)
  permisos = {
    db = [
      { Effect = "Allow", Action = ["rds-data:ExecuteStatement", "rds-data:BatchExecuteStatement", "rds-data:BeginTransaction", "rds-data:CommitTransaction", "rds-data:RollbackTransaction"], Resource = var.db_cluster_arn },
      { Effect = "Allow", Action = "secretsmanager:GetSecretValue", Resource = var.db_secret_arn },
    ]
    eventos = [
      { Effect = "Allow", Action = "events:PutEvents", Resource = var.event_bus_arn },
    ]
    cola_notas = [
      { Effect = "Allow", Action = ["sqs:SendMessage", "sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"], Resource = var.queue_arns["note-writes"] },
    ]
    cola_eventos = [
      { Effect = "Allow", Action = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"], Resource = var.queue_arns["domain-events"] },
    ]
    cola_push = [
      { Effect = "Allow", Action = ["sqs:SendMessage", "sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"], Resource = var.queue_arns["push-deliveries"] },
    ]
    cola_media = [
      { Effect = "Allow", Action = ["sqs:SendMessage", "sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes"], Resource = var.queue_arns["media-jobs"] },
    ]
    recordatorios = [
      { Effect = "Allow", Action = ["scheduler:CreateSchedule", "scheduler:DeleteSchedule"], Resource = "*" },
      { Effect = "Allow", Action = "iam:PassRole", Resource = var.scheduler_role_arn },
    ]
    notificaciones = [
      { Effect = "Allow", Action = ["dynamodb:PutItem", "dynamodb:Query", "dynamodb:UpdateItem"], Resource = var.table_arn },
    ]
    social = [
      { Effect = "Allow", Action = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem", "dynamodb:Query", "dynamodb:BatchWriteItem"], Resource = var.social_table_arn },
    ]
    vapid = length(var.vapid_parameter_arns) == 0 ? [] : [
      { Effect = "Allow", Action = "ssm:GetParameter", Resource = var.vapid_parameter_arns },
    ]
    websocket = [
      { Effect = "Allow", Action = "execute-api:ManageConnections", Resource = "${aws_apigatewayv2_api.ws.execution_arn}/*" },
    ]
    grabaciones = [
      { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject", "s3:PutObjectTagging"], Resource = "${var.bucket_arn}/*" },
    ]
    archivos = [
      { Effect = "Allow", Action = ["s3:PutObject", "s3:GetObject", "s3:DeleteObject"], Resource = "${var.bucket_arn}/notas/*" },
    ]
    # Un canal y una sala de chat por anfitrión, etiquetados con su ambiente
    video = [
      { Effect = "Allow", Action = ["ivs:CreateChannel", "ivs:TagResource"], Resource = [var.video.arn_canales, var.video.arn_claves, var.video.recording_configuration_arn] },
      { Effect = "Allow", Action = ["ivs:GetChannel", "ivs:GetStream"], Resource = var.video.arn_canales },
      { Effect = "Allow", Action = ["ivs:ListStreamKeys", "ivs:GetStreamKey"], Resource = var.video.arn_claves },
      { Effect = "Allow", Action = ["ivschat:CreateRoom", "ivschat:TagResource", "ivschat:CreateChatToken", "ivschat:SendEvent"], Resource = var.video.arn_salas },
      { Effect = "Allow", Action = "ssm:GetParameter", Resource = var.video.parameter_arns },
      { Effect = "Allow", Action = "s3:ListBucket", Resource = var.bucket_arn, Condition = { StringLike = { "s3:prefix" = "ivs/*" } } },
    ]
  }

  functions = {
    identidad      = { timeout = 15, memory = 512, permisos = ["db"] }
    comunidades    = { timeout = 15, memory = 512, permisos = ["db", "eventos"] }
    notas          = { timeout = 30, memory = 512, permisos = ["db", "eventos", "cola_notas", "social", "websocket", "archivos"] }
    tareas         = { timeout = 15, memory = 512, permisos = ["db", "recordatorios"] }
    notificaciones = { timeout = 20, memory = 512, permisos = ["db", "eventos", "cola_eventos", "cola_push", "recordatorios", "notificaciones", "social", "vapid", "websocket"] }
    streaming      = { timeout = 300, memory = 512, permisos = ["db", "eventos", "cola_media", "recordatorios", "grabaciones", "video"] }
  }

  # Tope de ejecuciones a la vez de cada Lambda (de las 1 000 de la cuenta). Es un freno de gasto:
  # si una entra en un bucle, no se come la cuenta entera, y la alarma de throttles avisa.
  # dev y prod reservan 310 cada uno y qa la mitad: 775 de los 900 que AWS deja reservar.
  topes = {
    identidad      = 50
    comunidades    = 50
    notas          = 100 # la más usada: abrir, guardar y compartir apuntes
    tareas         = 50
    notificaciones = 50
    streaming      = 10 # registrar una grabación etiqueta cientos de archivos de S3
  }

  reservadas = { for k, t in local.topes : k => var.stage == "qa" ? ceil(t / 2) : t }

  # Qué cola lee cada dominio
  colas = {
    note-writes     = "notas"
    domain-events   = "notificaciones"
    push-deliveries = "notificaciones"
    media-jobs      = "streaming"
  }

  # Qué Lambda atiende cada ruta de la API. API Gateway elige la ruta más específica.
  rutas = {
    "ANY /push/{proxy+}"               = "notificaciones"
    "ANY /auth/{proxy+}"               = "identidad"
    "ANY /me"                          = "identidad"
    "ANY /communities"                 = "comunidades"
    "ANY /communities/{proxy+}"        = "comunidades"
    "ANY /notes"                       = "notas"
    "ANY /notes/{proxy+}"              = "notas"
    "ANY /files"                       = "notas"
    "ANY /folders"                     = "notas"
    "ANY /folders/{proxy+}"            = "notas"
    "ANY /communities/{id}/notes"      = "notas"
    "ANY /reminders"                   = "tareas"
    "ANY /reminders/{proxy+}"          = "tareas"
    "ANY /notifications"               = "notificaciones"
    "ANY /notifications/{proxy+}"      = "notificaciones"
    "ANY /streams/{proxy+}"            = "streaming"
    "ANY /recordings/{proxy+}"         = "streaming"
    "ANY /communities/{id}/streams"    = "streaming"
    "ANY /communities/{id}/recordings" = "streaming"
    "ANY /internal/{proxy+}"           = "streaming"
  }
}

resource "aws_iam_role" "lambda" {
  for_each           = local.functions
  name               = "${var.prefix}-lambda-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

resource "aws_iam_role_policy_attachment" "logs" {
  for_each   = local.functions
  role       = aws_iam_role.lambda[each.key].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "app" {
  for_each = local.functions
  name     = "${var.prefix}-lambda-${each.key}"
  role     = aws_iam_role.lambda[each.key].id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = flatten([for p in each.value.permisos : local.permisos[p]])
  })
}

# Logs de cada Lambda. Sin esto, Lambda crea el grupo sola: sin vencimiento y fuera de Terraform,
# así que el destroy no lo borra.
resource "aws_cloudwatch_log_group" "lambda" {
  #checkov:skip=CKV_AWS_158:Cifrado con la llave de CloudWatch; una llave propia cuesta 1 USD al mes.
  for_each          = local.functions
  name              = "/aws/lambda/${var.prefix}-${each.key}"
  retention_in_days = 365
}

resource "aws_lambda_function" "this" {
  #checkov:skip=CKV_AWS_117:Las Lambdas van fuera de la VPC (diagrama, etiqueta 9): así no necesitan NAT.
  #checkov:skip=CKV_AWS_116:Ninguna se invoca en modo asíncrono: la API espera la respuesta y las colas ya tienen su DLQ.
  #checkov:skip=CKV_AWS_173:Las variables se cifran con la llave de Lambda; la clave de Aurora no está aquí, está en Secrets Manager.
  #checkov:skip=CKV_AWS_272:Solo el pipeline puede subir código (rol por OIDC y rama protegida); firmar el código no está en el diagrama.
  #checkov:skip=CKV_AWS_50:Las trazas de X-Ray no están en el diagrama; los logs de cada Lambda van a CloudWatch.
  for_each         = local.functions
  function_name    = "${var.prefix}-${each.key}"
  role             = aws_iam_role.lambda[each.key].arn
  runtime          = "nodejs22.x"
  architectures    = ["arm64"]
  handler          = "index.handler"
  timeout          = each.value.timeout
  memory_size      = each.value.memory
  filename         = data.archive_file.bundle.output_path
  source_code_hash = data.archive_file.bundle.output_base64sha256
  depends_on       = [aws_cloudwatch_log_group.lambda] # el grupo existe antes de que la Lambda escriba

  environment {
    variables = merge(
      var.environment,
      { WS_ENDPOINT = "${replace(aws_apigatewayv2_api.ws.api_endpoint, "wss://", "https://")}/${var.prefix}" },
      each.key == "streaming" ? { PATH = "/opt/bin:/usr/local/bin:/usr/bin:/bin" } : {},
    )
  }

  reserved_concurrent_executions = local.reservadas[each.key] # ver local.topes
}

resource "aws_lambda_event_source_mapping" "queues" {
  for_each                = local.colas
  event_source_arn        = var.queue_arns[each.key]
  function_name           = aws_lambda_function.this[each.value].arn
  batch_size              = each.key == "media-jobs" ? 1 : 10
  function_response_types = ["ReportBatchItemFailures"]

  scaling_config {
    # note-writes: máximo 5 para no saturar Aurora (RNF-18); nunca más que lo reservado por la función
    maximum_concurrency = min(each.key == "note-writes" ? 5 : 10, local.reservadas[local.colas[each.key]])
  }
}

resource "aws_apigatewayv2_api" "http" {
  name          = "${var.prefix}-api"
  protocol_type = "HTTP"
  dynamic "cors_configuration" {
    for_each = length(var.web_origins) > 0 ? [1] : []
    content {
      allow_origins = var.web_origins
      allow_methods = ["GET", "POST", "PUT", "PATCH", "DELETE"]
      allow_headers = ["authorization", "content-type"]
    }
  }
}

resource "aws_apigatewayv2_integration" "http" {
  for_each               = local.functions
  api_id                 = aws_apigatewayv2_api.http.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.this[each.key].invoke_arn
  payload_format_version = "2.0"
}

# Authorizer de Cognito: API Gateway revisa el token antes de llamar a la Lambda.
# Un pedido sin token válido recibe 401 y no gasta una ejecución de Lambda.
resource "aws_apigatewayv2_authorizer" "cognito" {
  count            = var.jwt_issuer == "" ? 0 : 1
  api_id           = aws_apigatewayv2_api.http.id
  name             = "${var.prefix}-cognito"
  authorizer_type  = "JWT"
  identity_sources = ["$request.header.Authorization"]
  jwt_configuration {
    issuer   = var.jwt_issuer
    audience = var.jwt_audience
  }
}

locals {
  # Rutas sin token de Cognito: el inicio de sesión local y las internas (que piden su propio secreto)
  rutas_publicas = ["ANY /auth/{proxy+}", "ANY /internal/{proxy+}"]

  # Un método por ruta: con ANY, el OPTIONS del navegador caía en el authorizer y recibía 401.
  # Sin ruta para OPTIONS, API Gateway responde el preflight solo, con los encabezados CORS.
  rutas_por_metodo = merge([
    for ruta, funcion in local.rutas : {
      for metodo in ["GET", "POST", "PUT", "PATCH", "DELETE"] :
      replace(ruta, "ANY ", "${metodo} ") => { funcion = funcion, publica = contains(local.rutas_publicas, ruta) }
    }
  ]...)
}

resource "aws_apigatewayv2_route" "this" {
  #checkov:skip=CKV_AWS_309:Todas las rutas usan el authorizer de Cognito, salvo /auth (inicio de sesión) e /internal (secreto propio).
  for_each           = local.rutas_por_metodo
  api_id             = aws_apigatewayv2_api.http.id
  route_key          = each.key
  target             = "integrations/${aws_apigatewayv2_integration.http[each.value.funcion].id}"
  authorization_type = var.jwt_issuer == "" || each.value.publica ? "NONE" : "JWT"
  authorizer_id      = var.jwt_issuer == "" || each.value.publica ? null : aws_apigatewayv2_authorizer.cognito[0].id
}

# Logs de acceso de la API: quién llamó, a qué ruta y qué respondió
resource "aws_cloudwatch_log_group" "api" {
  #checkov:skip=CKV_AWS_158:Cifrado con la llave de CloudWatch; una llave propia cuesta 1 USD al mes.
  name              = "/aws/apigateway/${var.prefix}-api"
  retention_in_days = 365
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.http.id
  name        = "$default"
  auto_deploy = true
  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api.arn
    # estado y ms sin comillas: Logs Insights los toma como números (percentiles en el dashboard)
    format = "{\"requestId\":\"$context.requestId\",\"ip\":\"$context.identity.sourceIp\",\"metodo\":\"$context.httpMethod\",\"ruta\":\"$context.routeKey\",\"estado\":$context.status,\"ms\":$context.responseLatency}"
  }
  default_route_settings {
    # RNF-09: 1 400 usuarios leyendo cada 5 a 15 s son ~280 solicitudes/s en el pico
    throttling_burst_limit = 1000
    throttling_rate_limit  = 500
  }
}

resource "aws_lambda_permission" "apigw" {
  for_each      = local.functions
  statement_id  = "AllowApiGateway"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.this[each.key].function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.http.execution_arn}/*/*"
}

# ---------- WebSocket: tiempo real (avisos y notas en vivo) ----------
resource "aws_apigatewayv2_api" "ws" {
  name                       = "${var.prefix}-ws"
  protocol_type              = "WEBSOCKET"
  route_selection_expression = "$request.body.type"
}

resource "aws_apigatewayv2_integration" "ws" {
  api_id           = aws_apigatewayv2_api.ws.id
  integration_type = "AWS_PROXY"
  integration_uri  = aws_lambda_function.this["notas"].invoke_arn
}

resource "aws_apigatewayv2_route" "ws" {
  #checkov:skip=CKV_AWS_309:Las API WebSocket validan el token en la Lambda durante $connect.
  for_each  = toset(["$connect", "$disconnect", "$default"])
  api_id    = aws_apigatewayv2_api.ws.id
  route_key = each.key
  target    = "integrations/${aws_apigatewayv2_integration.ws.id}"
}

resource "aws_apigatewayv2_stage" "ws" {
  #checkov:skip=CKV2_AWS_51:Los navegadores no presentan certificado de cliente; cada conexión valida su token.
  #checkov:skip=CKV_AWS_76:Los logs de cada conexión quedan en la Lambda notas.
  api_id      = aws_apigatewayv2_api.ws.id
  name        = var.prefix
  auto_deploy = true

  default_route_settings {
    throttling_burst_limit = 100
    throttling_rate_limit  = 50
  }
}

resource "aws_lambda_permission" "ws" {
  statement_id  = "AllowApiGatewayWebSocket"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.this["notas"].function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.ws.execution_arn}/*/*"
}

output "api_url" {
  value = aws_apigatewayv2_api.http.api_endpoint
}

output "api_id" {
  value = aws_apigatewayv2_api.http.id
}

# Nombre de cada Lambda, para sus alarmas (módulo monitoring)
output "function_names" {
  value = { for k, f in aws_lambda_function.this : k => f.function_name }
}

output "ws_api_id" {
  value = aws_apigatewayv2_api.ws.id
}

output "ws_url" {
  value = aws_apigatewayv2_stage.ws.invoke_url
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.api.name
}
