# Video en vivo con Amazon IVS (etiquetas 5, 15 y 22 del diagrama).
# Los canales y las salas de chat los crea la Lambda de Streaming, uno por anfitrión.
# Aquí va lo que comparten: la grabación en S3, las llaves de firma y el aviso de fin de grabación.

terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
    tls = {
      source = "hashicorp/tls"
    }
  }
}

variable "prefix" {
  type = string
}

variable "bucket_name" {
  type = string
}

variable "media_jobs_queue" {
  description = "Fila media-jobs, donde llega el aviso de fin de grabación"
  type        = object({ arn = string, url = string })
}

data "aws_caller_identity" "me" {}
data "aws_region" "this" {}

# Canales privados: el servidor firma un token por espectador (RNF-14)
resource "tls_private_key" "reproduccion" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P384"
}

resource "aws_ivs_playback_key_pair" "this" {
  name       = "${var.prefix}-reproduccion"
  public_key = tls_private_key.reproduccion.public_key_pem
}

resource "aws_ssm_parameter" "llave_reproduccion" {
  #checkov:skip=CKV_AWS_337:Cifrada con la llave de AWS (aws/ssm); una llave propia cuesta 1 USD al mes.
  name  = "${var.prefix}-ivs-llave-reproduccion"
  type  = "SecureString"
  value = tls_private_key.reproduccion.private_key_pem
}

# Las grabaciones se ven por CloudFront con cookies firmadas (origen 2)
resource "tls_private_key" "grabaciones" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "aws_cloudfront_public_key" "grabaciones" {
  name        = "${var.prefix}-grabaciones"
  encoded_key = tls_private_key.grabaciones.public_key_pem
}

resource "aws_cloudfront_key_group" "grabaciones" {
  name  = "${var.prefix}-grabaciones"
  items = [aws_cloudfront_public_key.grabaciones.id]
}

resource "aws_ssm_parameter" "llave_grabaciones" {
  #checkov:skip=CKV_AWS_337:Cifrada con la llave de AWS (aws/ssm); una llave propia cuesta 1 USD al mes.
  name  = "${var.prefix}-cloudfront-llave-grabaciones"
  type  = "SecureString"
  value = tls_private_key.grabaciones.private_key_pem
}

# IVS escribe cada directo en HLS en el bucket de grabaciones
resource "aws_ivs_recording_configuration" "this" {
  name                               = "${var.prefix}-grabacion"
  recording_reconnect_window_seconds = 60 # RNF-16: si el transmisor vuelve antes, queda una sola grabación

  destination_configuration {
    s3 {
      bucket_name = var.bucket_name
    }
  }

  # El provider no deja usar DISABLED: una miniatura por minuto, que expira con la grabación
  thumbnail_configuration {
    recording_mode          = "INTERVAL"
    target_interval_seconds = 60
  }
}

# Al terminar una grabación, IVS lo avisa en el bus por defecto y la Lambda de Streaming la registra
resource "aws_cloudwatch_event_rule" "grabacion_terminada" {
  name        = "${var.prefix}-ivs-grabacion-terminada"
  description = "Fin de una grabación de IVS de ${var.prefix}"
  event_pattern = jsonencode({
    source        = ["aws.ivs"]
    "detail-type" = ["IVS Recording State Change"]
    detail = {
      recording_status = ["Recording End"]
      channel_name     = [{ prefix = "${var.prefix}-" }] # dev y prod están en la misma cuenta
    }
  })
}

resource "aws_cloudwatch_event_target" "grabacion_terminada" {
  rule = aws_cloudwatch_event_rule.grabacion_terminada.name
  arn  = var.media_jobs_queue.arn
  input_transformer {
    input_paths = {
      canal   = "$.resources[0]"
      prefijo = "$.detail.recording_s3_key_prefix"
    }
    input_template = <<-EOT
      {"kind": "ivs-recording-end", "channelArn": "<canal>", "prefix": "<prefijo>"}
    EOT
  }
}

resource "aws_sqs_queue_policy" "media_jobs" {
  queue_url = var.media_jobs_queue.url
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = var.media_jobs_queue.arn
      Condition = { ArnEquals = { "aws:SourceArn" = aws_cloudwatch_event_rule.grabacion_terminada.arn } }
    }]
  })
}

locals {
  ivs = "arn:aws:ivs:${data.aws_region.this.region}:${data.aws_caller_identity.me.account_id}"
}

output "recording_configuration_arn" {
  value = aws_ivs_recording_configuration.this.arn
}

output "llave_reproduccion_param" {
  value = aws_ssm_parameter.llave_reproduccion.name
}

output "llave_grabaciones_param" {
  value = aws_ssm_parameter.llave_grabaciones.name
}

output "parameter_arns" {
  value = [aws_ssm_parameter.llave_reproduccion.arn, aws_ssm_parameter.llave_grabaciones.arn]
}

output "cloudfront_key_pair_id" {
  value = aws_cloudfront_public_key.grabaciones.id
}

output "cloudfront_key_group_id" {
  value = aws_cloudfront_key_group.grabaciones.id
}

output "arn_canales" {
  value = "${local.ivs}:channel/*"
}

output "arn_claves" {
  value = "${local.ivs}:stream-key/*"
}

output "arn_salas" {
  value = "arn:aws:ivschat:${data.aws_region.this.region}:${data.aws_caller_identity.me.account_id}:room/*"
}
