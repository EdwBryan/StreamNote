# Alarmas que avisan al equipo por correo (SNS).
# RNF-12: si más del 2 % de las solicitudes a la API fallan durante 5 minutos, llega un correo al equipo.

variable "prefix" {
  type = string
}

variable "api_id" {
  type = string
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
  alarm_description   = "Más del 2 % de las solicitudes a la API devolvieron 5xx en 5 minutos"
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
  alarm_description   = "Hay mensajes en la DLQ de ${each.key}: fallaron todos sus reintentos"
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
  alarm_description   = "La Lambda ${each.key} falló en los últimos 5 minutos"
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
  alarm_description   = "La Lambda ${each.key} rechazó solicitudes por falta de capacidad"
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
    ]
  })
}

output "dashboard_url" {
  value = "https://${local.region}.console.aws.amazon.com/cloudwatch/home?region=${local.region}#dashboards/dashboard/${aws_cloudwatch_dashboard.this.dashboard_name}"
}
