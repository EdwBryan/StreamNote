# Alarmas que avisan al equipo por correo (SNS).
# RNF-12: si más del 2 % de las solicitudes a la API fallan durante 5 minutos, llega un correo al equipo.

variable "prefix" {
  type = string
}

variable "api_id" {
  type = string
}

variable "ws_api_id" {
  type = string
}

variable "db_cluster_arn" {
  description = "Aurora: el aviso de failover se crea después del cluster"
  type        = string
}

variable "dlq_names" {
  description = "Nombre de cada DLQ, por cola"
  type        = map(string)
}

variable "function_names" {
  description = "Nombre de cada Lambda, por dominio"
  type        = map(string)
}

variable "alert_email" {
  description = "Correo del equipo. Viene del secreto ALERT_EMAIL de GitHub; vacío = sin suscripción"
  type        = string
  default     = ""
  sensitive   = true
}

resource "aws_sns_topic" "alertas" {
  #checkov:skip=CKV_AWS_26:Con la llave administrada aws/sns CloudWatch no puede publicar la alarma; haría falta una llave propia (1 USD al mes) para un aviso que no lleva datos de usuarios.
  name = "${var.prefix}-alertas"
}

resource "aws_sns_topic_subscription" "correo" {
  count     = var.alert_email == "" ? 0 : 1
  topic_arn = aws_sns_topic.alertas.arn
  protocol  = "email" # AWS manda un correo para confirmar la suscripción
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_metric_alarm" "errores_api" {
  alarm_name          = "${var.prefix}-api-errores"
  alarm_description   = "Más del 2 % de las solicitudes a la API devolvieron 5xx en 5 minutos (RNF-12)"
  comparison_operator = "GreaterThanThreshold"
  threshold           = 2
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]

  metric_query {
    id          = "tasa"
    expression  = "IF(solicitudes > 0, 100 * errores / solicitudes, 0)"
    label       = "% de errores 5xx"
    return_data = true
  }

  metric_query {
    id = "errores"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "5xx"
      period      = 300
      stat        = "Sum"
      dimensions  = { ApiId = var.api_id }
    }
  }

  metric_query {
    id = "solicitudes"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "Count"
      period      = 300
      stat        = "Sum"
      dimensions  = { ApiId = var.api_id }
    }
  }
}

# RNF-05 y RNF-10: un mensaje en una DLQ es una operación que falló todos sus reintentos.
# Queda guardado 14 días, pero alguien tiene que revisarlo.
resource "aws_cloudwatch_metric_alarm" "dlq" {
  for_each            = var.dlq_names
  alarm_name          = "${var.prefix}-dlq-${each.key}"
  alarm_description   = "Hay mensajes en la DLQ de ${each.key}: fallaron todos sus reintentos (${lookup(local.rnf_dlq, each.key, "RNF-10")})"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = each.value }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-10: una Lambda que falla (excepción o tiempo agotado) avisa al equipo.
resource "aws_cloudwatch_metric_alarm" "lambda_errores" {
  for_each            = var.function_names
  alarm_name          = "${var.prefix}-lambda-${each.key}-errores"
  alarm_description   = "La Lambda ${each.key} falló en los últimos 5 minutos (RNF-10)"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = each.value }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-09: si una Lambda llega a su tope de ejecuciones a la vez, rechaza las nuevas (throttle).
resource "aws_cloudwatch_metric_alarm" "lambda_throttles" {
  for_each            = var.function_names
  alarm_name          = "${var.prefix}-lambda-${each.key}-throttles"
  alarm_description   = "La Lambda ${each.key} rechazó solicitudes por falta de capacidad (RNF-09 y RNF-10)"
  namespace           = "AWS/Lambda"
  metric_name         = "Throttles"
  dimensions          = { FunctionName = each.value }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# ---------- Dashboard: uso, rendimiento y errores de cada ambiente ----------

variable "api_log_group" {
  description = "Grupo de logs de acceso de la API (una línea JSON por solicitud)"
  type        = string
}

variable "distribution_id" {
  type = string
}

variable "table_names" {
  description = "Tablas de DynamoDB, por nombre corto"
  type        = map(string)
}

data "aws_region" "this" {}

locals {
  region = data.aws_region.this.region
  logs   = "SOURCE '${var.api_log_group}'"

  # Lo mismo que el ejemplo con Loki, pero sobre los logs de acceso de API Gateway
  consultas = {
    "uso-de-endpoints"  = "fields ruta | stats count(*) as solicitudes by ruta | sort solicitudes desc"
    "metodos-http"      = "fields metodo | stats count(*) as solicitudes by metodo"
    "codigos-de-estado" = "fields estado | stats count(*) as solicitudes by estado | sort estado"
    "ips-que-consultan" = "fields ip | stats count(*) as solicitudes by ip | sort solicitudes desc | limit 10"
    "latencia-por-ruta" = "fields ruta, ms | filter estado < 400 | stats count(*) as solicitudes, pct(ms, 50) as p50, pct(ms, 90) as p90, pct(ms, 99) as p99, max(ms) as maximo by ruta | sort p90 desc"
    "errores-recientes" = "fields @timestamp, metodo, ruta, estado, ms, ip | filter estado >= 400 | sort @timestamp desc | limit 50"
  }

  log = { for k, q in local.consultas : k => "${local.logs} | ${q}" }

  lambdas = [for k, f in var.function_names : f]
}

# Quedan guardadas en CloudWatch → Logs Insights → Consultas guardadas
resource "aws_cloudwatch_query_definition" "api" {
  for_each        = local.consultas
  name            = "${var.prefix}/${each.key}"
  log_group_names = [var.api_log_group]
  query_string    = each.value
}

resource "aws_cloudwatch_dashboard" "this" {
  dashboard_name = var.prefix
  dashboard_body = jsonencode({
    widgets = [
      { type = "text", x = 0, y = 0, width = 24, height = 2, properties = { markdown = "## StreamNote (${var.prefix})\nUso y rendimiento de la API (logs de acceso), Lambdas, Aurora, DynamoDB, CloudFront, WAF e IVS. Las alarmas avisan por correo (SNS)." } },

      { type = "log", x = 0, y = 2, width = 12, height = 7, properties = { title = "Uso de endpoints", region = local.region, view = "bar", query = local.log["uso-de-endpoints"] } },
      { type = "log", x = 12, y = 2, width = 6, height = 7, properties = { title = "Métodos HTTP", region = local.region, view = "pie", query = local.log["metodos-http"] } },
      { type = "log", x = 18, y = 2, width = 6, height = 7, properties = { title = "Códigos de estado", region = local.region, view = "pie", query = local.log["codigos-de-estado"] } },

      { type = "log", x = 0, y = 9, width = 16, height = 7, properties = { title = "Latencia por ruta (ms)", region = local.region, view = "table", query = local.log["latencia-por-ruta"] } },
      { type = "log", x = 16, y = 9, width = 8, height = 7, properties = { title = "IPs que más consultan", region = local.region, view = "table", query = local.log["ips-que-consultan"] } },

      {
        type = "metric", x = 0, y = 16, width = 8, height = 6,
        properties = {
          title = "API: solicitudes y errores", region = local.region, view = "timeSeries", stat = "Sum", period = 60,
          metrics = [
            ["AWS/ApiGateway", "Count", "ApiId", var.api_id, { label = "Solicitudes" }],
            [".", "4xx", ".", ".", { label = "4xx" }],
            [".", "5xx", ".", ".", { label = "5xx" }],
          ]
        }
      },
      {
        type = "metric", x = 8, y = 16, width = 8, height = 6,
        properties = {
          title = "API: latencia (ms)", region = local.region, view = "timeSeries", period = 60,
          metrics = [
            ["AWS/ApiGateway", "Latency", "ApiId", var.api_id, { stat = "p50", label = "p50" }],
            ["...", { stat = "p90", label = "p90" }],
            ["...", { stat = "p99", label = "p99" }],
          ]
        }
      },
      {
        type = "metric", x = 16, y = 16, width = 8, height = 6,
        properties = {
          title   = "Lambdas: ejecuciones a la vez", region = local.region, view = "timeSeries", stat = "Maximum", period = 60,
          metrics = [for f in local.lambdas : ["AWS/Lambda", "ConcurrentExecutions", "FunctionName", f]]
        }
      },

      {
        type = "metric", x = 0, y = 22, width = 8, height = 6,
        properties = {
          title   = "Lambdas: duración p90 (ms)", region = local.region, view = "timeSeries", stat = "p90", period = 60,
          metrics = [for f in local.lambdas : ["AWS/Lambda", "Duration", "FunctionName", f]]
        }
      },
      {
        type = "metric", x = 8, y = 22, width = 8, height = 6,
        properties = {
          title = "Lambdas: errores y throttles", region = local.region, view = "timeSeries", stat = "Sum", period = 60,
          metrics = concat(
            [for f in local.lambdas : ["AWS/Lambda", "Errors", "FunctionName", f]],
            [for f in local.lambdas : ["AWS/Lambda", "Throttles", "FunctionName", f]],
          )
        }
      },
      {
        type = "metric", x = 16, y = 22, width = 8, height = 6,
        properties = {
          title = "Aurora: capacidad (ACU) y conexiones", region = local.region, view = "timeSeries", period = 60,
          metrics = [
            ["AWS/RDS", "ServerlessDatabaseCapacity", "DBClusterIdentifier", "${var.prefix}-db", { stat = "Maximum", label = "ACU" }],
            [".", "DatabaseConnections", ".", ".", { stat = "Maximum", label = "Conexiones", yAxis = "right" }],
          ]
        }
      },

      {
        type = "metric", x = 0, y = 28, width = 8, height = 6,
        properties = {
          title = "DynamoDB: lecturas y escrituras", region = local.region, view = "timeSeries", stat = "Sum", period = 60,
          metrics = concat(
            [for k, t in var.table_names : ["AWS/DynamoDB", "ConsumedReadCapacityUnits", "TableName", t, { label = "${k}: lecturas" }]],
            [for k, t in var.table_names : ["AWS/DynamoDB", "ConsumedWriteCapacityUnits", "TableName", t, { label = "${k}: escrituras" }]],
          )
        }
      },
      {
        type = "metric", x = 8, y = 28, width = 8, height = 6,
        properties = {
          title = "CloudFront y WAF", region = "us-east-1", view = "timeSeries", stat = "Sum", period = 300,
          metrics = [
            ["AWS/CloudFront", "Requests", "DistributionId", var.distribution_id, "Region", "Global", { label = "Solicitudes a la web" }],
            ["AWS/WAFV2", "BlockedRequests", "WebACL", "${var.prefix}-web", "Rule", "ALL", { label = "Bloqueadas por el WAF" }],
          ]
        }
      },
      {
        type = "metric", x = 16, y = 28, width = 8, height = 6,
        properties = {
          title   = "IVS: espectadores en vivo", region = local.region, view = "timeSeries", period = 60,
          metrics = [[{ expression = "SEARCH('{AWS/IVS,Channel} MetricName=\"ConcurrentViews\"', 'Maximum', 60)", label = "Espectadores", id = "e1" }]]
        }
      },

      { type = "log", x = 0, y = 34, width = 24, height = 6, properties = { title = "Últimos errores de la API (4xx y 5xx)", region = local.region, view = "table", query = local.log["errores-recientes"] } },

      # RNF medidos
      {
        type = "metric", x = 0, y = 40, width = 6, height = 6,
        properties = {
          title = "Disponibilidad medida de la API (%)", region = local.region, view = "singleValue", period = 86400, setPeriodToTimeRange = true,
          metrics = [
            [{ expression = local.disponibilidad, label = "Disponibilidad", id = "d" }],
            ["AWS/ApiGateway", "Count", "ApiId", var.api_id, { id = "total", stat = "Sum", visible = false }],
            [".", "5xx", ".", ".", { id = "errores", stat = "Sum", visible = false }],
          ]
        }
      },
      {
        type = "metric", x = 6, y = 40, width = 9, height = 6,
        properties = {
          title = "Colas: espera del mensaje más viejo (s)", region = local.region, view = "timeSeries", stat = "Maximum", period = 60,
          metrics = [
            ["AWS/SQS", "ApproximateAgeOfOldestMessage", "QueueName", "${var.prefix}-note-writes", { label = "Escrituras de notas" }],
            ["...", "${var.prefix}-domain-events", { label = "Eventos (avisos)" }],
          ]
          annotations = { horizontal = [{ label = "Límite RNF-18", value = 300 }] }
        }
      },
      {
        type = "metric", x = 15, y = 40, width = 9, height = 6,
        properties = {
          title       = "Tiempo hasta que la grabación está lista (s)", region = local.region, view = "timeSeries", stat = "Maximum", period = 300,
          metrics     = [["StreamNote", "GrabacionListaSegundos", "Ambiente", local.ambiente, { label = "Grabación lista" }]]
          annotations = { horizontal = [{ label = "Límite RNF-08", value = 900 }] }
        }
      },

      # Estado de las alarmas de cada RNF, para auditar los números del documento
      {
        type = "alarm", x = 0, y = 46, width = 24, height = 8,
        properties = {
          title = "Alarmas de los RNF"
          alarms = concat(
            [
              aws_cloudwatch_metric_alarm.disponibilidad.arn, aws_cloudwatch_metric_alarm.copia_fallida.arn,
              aws_cloudwatch_metric_alarm.api_lenta.arn, aws_cloudwatch_metric_alarm.ip_bloqueada.arn,
              aws_cloudwatch_metric_alarm.grabacion_lenta.arn, aws_cloudwatch_metric_alarm.capacidad_lambda.arn,
              aws_cloudwatch_metric_alarm.errores_api.arn, aws_cloudwatch_metric_alarm.tiempo_real.arn,
              aws_cloudwatch_metric_alarm.accesos_rechazados.arn, aws_cloudwatch_metric_alarm.recordatorio_perdido.arn,
              aws_cloudwatch_metric_alarm.escrituras_atrasadas.arn, aws_cloudwatch_metric_alarm.corte.arn,
            ],
            [for a in aws_cloudwatch_metric_alarm.dlq : a.arn],
          )
        }
      },
    ]
  })
}

output "dashboard_url" {
  value = "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.this.dashboard_name}"
}

# ---------- RNF medidos: colas, grabaciones y disponibilidad ----------

locals {
  ambiente = replace(var.prefix, "streamnote-", "") # dev o prod
  # Si hubo pocas solicitudes, un solo error no cuenta como caída
  disponibilidad = "IF(total > 100, 100 * (1 - errores / total), 100)"
}

# RNF-18: lo que pasa el límite espera en la cola, pero se aplica en menos de 5 minutos
resource "aws_cloudwatch_metric_alarm" "escrituras_atrasadas" {
  alarm_name          = "${var.prefix}-note-writes-atrasadas"
  alarm_description   = "Una escritura de notas lleva más de 5 minutos esperando en la cola (RNF-18)"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  dimensions          = { QueueName = "${var.prefix}-note-writes" }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 300
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-08: la grabación está lista como máximo 15 minutos después de terminar el directo.
# La métrica la publica la Lambda de Streaming al registrar cada grabación.
resource "aws_cloudwatch_metric_alarm" "grabacion_lenta" {
  alarm_name          = "${var.prefix}-grabacion-lenta"
  alarm_description   = "Una grabación tardó más de 15 minutos en estar lista (RNF-08)"
  namespace           = "StreamNote"
  metric_name         = "GrabacionListaSegundos"
  dimensions          = { Ambiente = local.ambiente }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 900
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-01: corte continuo. Avisa si la mayoría de las solicitudes falla en 3 periodos seguidos de 5 minutos
resource "aws_cloudwatch_metric_alarm" "corte" {
  alarm_name          = "${var.prefix}-api-corte"
  alarm_description   = "La API falló en más de la mitad de las solicitudes durante 15 minutos seguidos (RNF-01)"
  comparison_operator = "LessThanThreshold"
  threshold           = 50
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
  ok_actions          = [aws_sns_topic.alertas.arn] # el segundo correo marca el fin del corte

  metric_query {
    id          = "disponibilidad"
    expression  = "IF(total > 10, 100 * (1 - errores / total), 100)"
    label       = "Disponibilidad cada 5 minutos (%)"
    return_data = true
  }
  metric_query {
    id = "total"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "Count"
      dimensions  = { ApiId = var.api_id }
      period      = 300
      stat        = "Sum"
    }
  }
  metric_query {
    id = "errores"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "5xx"
      dimensions  = { ApiId = var.api_id }
      period      = 300
      stat        = "Sum"
    }
  }
}

# RNF-01: disponibilidad medida de la API, hora por hora: avisa si baja de 99.5 %
resource "aws_cloudwatch_metric_alarm" "disponibilidad" {
  alarm_name          = "${var.prefix}-api-disponibilidad"
  alarm_description   = "La API respondió con error a más del 0.5 % de las solicitudes en la última hora (RNF-01)"
  comparison_operator = "LessThanThreshold"
  threshold           = 99.5
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]

  metric_query {
    id          = "disponibilidad"
    expression  = local.disponibilidad
    label       = "Disponibilidad (%)"
    return_data = true
  }
  metric_query {
    id = "total"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "Count"
      dimensions  = { ApiId = var.api_id }
      period      = 3600
      stat        = "Sum"
    }
  }
  metric_query {
    id = "errores"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "5xx"
      dimensions  = { ApiId = var.api_id }
      period      = 3600
      stat        = "Sum"
    }
  }
}

# ---------- Alarmas del resto de los RNF ----------
# RNF-07, 15 y 16 no tienen métrica en AWS: se sustentan con el SLA de IVS, el dashboard y las pruebas.

locals {
  rnf_dlq = {
    note-writes     = "RNF-05"
    domain-events   = "RNF-10 y RNF-17"
    push-deliveries = "RNF-11"
    media-jobs      = "RNF-08 y RNF-10"
  }
}

# RNF-02: la copia diaria tiene que terminar bien
resource "aws_cloudwatch_metric_alarm" "copia_fallida" {
  alarm_name          = "${var.prefix}-copia-fallida"
  alarm_description   = "Falló una copia de AWS Backup (RNF-02)"
  namespace           = "AWS/Backup"
  metric_name         = "NumberOfBackupJobsFailed"
  dimensions          = { BackupVaultName = "${var.prefix}-backup" }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-03: la API responde en menos de 2 s en el percentil 95
resource "aws_cloudwatch_metric_alarm" "api_lenta" {
  alarm_name          = "${var.prefix}-api-lenta"
  alarm_description   = "El percentil 95 de la API pasó de 2 segundos durante 5 minutos (RNF-03)"
  namespace           = "AWS/ApiGateway"
  metric_name         = "Latency"
  dimensions          = { ApiId = var.api_id }
  extended_statistic  = "p95"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 2000
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-04: avisa cuando Aurora cambia de zona; el correo deja la hora de inicio y fin
resource "aws_db_event_subscription" "failover" {
  name             = "${var.prefix}-failover"
  sns_topic        = aws_sns_topic.alertas.arn
  source_type      = "db-cluster"
  source_ids       = [element(split(":", var.db_cluster_arn), 6)]
  event_categories = ["failover", "failure"]
  depends_on       = [aws_sns_topic_policy.alertas]
}

# RDS solo puede publicar en el tema si la política lo permite
data "aws_caller_identity" "this" {}

data "aws_iam_policy_document" "alertas" {
  # La regla por defecto de SNS (publica cualquiera de esta cuenta): RDS la exige al crear el aviso de failover
  statement {
    sid       = "MismaCuenta"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alertas.arn]
    principals {
      type        = "AWS"
      identifiers = ["*"]
    }
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceOwner"
      values   = [data.aws_caller_identity.this.account_id]
    }
  }
  statement {
    sid       = "Cuenta"
    actions   = ["sns:Publish", "sns:Subscribe", "sns:GetTopicAttributes", "sns:SetTopicAttributes", "sns:ListSubscriptionsByTopic", "sns:DeleteTopic"]
    resources = [aws_sns_topic.alertas.arn]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.this.account_id}:root"]
    }
  }
  statement {
    sid       = "Servicios"
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alertas.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com", "events.rds.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.this.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alertas" {
  arn    = aws_sns_topic.alertas.arn
  policy = data.aws_iam_policy_document.alertas.json
}

# RNF-06: el WAF bloqueó a una IP por pasar las 3 000 solicitudes en 5 minutos
resource "aws_cloudwatch_metric_alarm" "ip_bloqueada" {
  alarm_name          = "${var.prefix}-ip-bloqueada"
  alarm_description   = "El WAF bloqueó a una IP que pasó el límite de 3 000 solicitudes en 5 minutos (RNF-06)"
  namespace           = "AWS/WAFV2"
  metric_name         = "BlockedRequests"
  dimensions          = { WebACL = "${var.prefix}-web", Rule = "limite-por-ip" }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-09: la cuenta se acerca a las 1 000 Lambdas a la vez
resource "aws_cloudwatch_metric_alarm" "capacidad_lambda" {
  alarm_name          = "${var.prefix}-capacidad-lambda"
  alarm_description   = "Hay más de 800 Lambdas a la vez en la cuenta, el 80 % de la cuota (RNF-09)"
  namespace           = "AWS/Lambda"
  metric_name         = "ConcurrentExecutions"
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 800
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-13: errores al entregar los cambios de una nota por el WebSocket
resource "aws_cloudwatch_metric_alarm" "tiempo_real" {
  alarm_name          = "${var.prefix}-tiempo-real-errores"
  alarm_description   = "El WebSocket de las notas compartidas tuvo errores en 5 minutos (RNF-13)"
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]

  metric_query {
    id          = "total"
    expression  = "integracion + ejecucion"
    label       = "Errores del WebSocket"
    return_data = true
  }
  metric_query {
    id = "integracion"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "IntegrationError"
      dimensions  = { ApiId = var.ws_api_id }
      period      = 300
      stat        = "Sum"
    }
  }
  metric_query {
    id = "ejecucion"
    metric {
      namespace   = "AWS/ApiGateway"
      metric_name = "ExecutionError"
      dimensions  = { ApiId = var.ws_api_id }
      period      = 300
      stat        = "Sum"
    }
  }
}

# RNF-14: muchos accesos rechazados seguidos pueden ser un intento de entrar sin permiso
resource "aws_cloudwatch_metric_alarm" "accesos_rechazados" {
  alarm_name          = "${var.prefix}-accesos-rechazados"
  alarm_description   = "La API rechazó más de 300 solicitudes (4xx) en 5 minutos (RNF-14)"
  namespace           = "AWS/ApiGateway"
  metric_name         = "4xx"
  dimensions          = { ApiId = var.api_id }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanThreshold"
  threshold           = 300
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}

# RNF-17: un recordatorio que agotó sus 3 reintentos (las programaciones de la cuenta están en el grupo default)
resource "aws_cloudwatch_metric_alarm" "recordatorio_perdido" {
  alarm_name          = "${var.prefix}-recordatorio-perdido"
  alarm_description   = "Un recordatorio agotó sus reintentos sin entregarse (RNF-17)"
  namespace           = "AWS/Scheduler"
  metric_name         = "InvocationDroppedCount"
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_sns_topic.alertas.arn]
}
