# Hosting de la web (React + Vite compilado): S3 privado detrás de CloudFront.
# El bucket no es público: solo CloudFront puede leerlo (Origin Access Control).
# Origen 2: las grabaciones de IVS en HLS, solo con cookies firmadas.

variable "prefix" {
  type = string
}

variable "grabaciones" {
  description = "Bucket de grabaciones y grupo de llaves que firma el acceso"
  type        = object({ domain = string, key_group_id = string })
}

variable "dominio" {
  description = "Dirección propia de la web (por ejemplo dev.streamnote.click); vacío = la de CloudFront"
  type        = string
  default     = ""
}

variable "zona_dns" {
  description = "Zona de Route 53 donde vive el dominio (la crea Route 53 al comprarlo)"
  type        = string
  default     = ""
}

variable "api" {
  description = "API HTTP servida en /api/* detrás de CloudFront y el secreto de origen que impide saltar el WAF"
  type        = object({ domain = string, secreto = string })
  sensitive   = true
}

variable "force_destroy" {
  description = "true en dev/qa: permite borrar el bucket aunque tenga archivos"
  type        = bool
  default     = false
}

resource "aws_s3_bucket" "web" {
  #checkov:skip=CKV_AWS_145:Cifrado SSE-S3 (AES-256). KMS agrega costo por solicitud y no cambia quién puede leerlo.
  #checkov:skip=CKV_AWS_18:Un bucket de logs de acceso no está en el diagrama; el acceso a los objetos ya pasa por CloudFront.
  #checkov:skip=CKV2_AWS_62:Nada reacciona a la subida de un archivo, no hace falta notificar eventos.
  #checkov:skip=CKV_AWS_144:Una sola región por diseño (diagrama y documento); replicar a otra región duplica el costo.
  bucket        = "${var.prefix}-web"
  force_destroy = var.force_destroy
}

# Cada despliegue pisa la web: se guarda la versión anterior 7 días por si hay que volver atrás
resource "aws_s3_bucket_versioning" "web" {
  bucket = aws_s3_bucket.web.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "web" {
  bucket     = aws_s3_bucket.web.id
  depends_on = [aws_s3_bucket_versioning.web]

  rule {
    id     = "versiones-viejas"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 7
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

resource "aws_s3_bucket_public_access_block" "web" {
  bucket                  = aws_s3_bucket.web.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_cloudfront_origin_access_control" "web" {
  name                              = "${var.prefix}-web"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# RNF-06: si una IP manda más de 300 solicitudes en 5 minutos, se bloquea
resource "aws_wafv2_web_acl" "web" {
  #checkov:skip=CKV_AWS_192:La regla de Log4j es para Java; el backend es Node.js.
  #checkov:skip=CKV2_AWS_31:Guardar cada solicitud del WAF no está en el diagrama; las métricas del WAF ya llegan a CloudWatch.
  name  = "${var.prefix}-web"
  scope = "CLOUDFRONT" # el WAF de CloudFront siempre vive en us-east-1

  default_action {
    allow {}
  }

  rule {
    name     = "limite-por-ip"
    priority = 1
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit                 = 3000 # RNF-06: un aula o el campus salen por una sola IP
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "limite-por-ip"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${var.prefix}-web"
    sampled_requests_enabled   = true
  }
}

resource "aws_cloudfront_distribution" "web" {
  #checkov:skip=CKV_AWS_174:Con dominio propio se exige TLS 1.2; sin dominio, el certificado de CloudFront no deja fijar la versión.
  #checkov:skip=CKV2_AWS_42:El certificado propio (ACM) se usa solo cuando hay dominio propio.
  #checkov:skip=CKV_AWS_86:Un bucket para los logs de CloudFront no está en el diagrama.
  #checkov:skip=CKV_AWS_310:Los orígenes son buckets de S3 (99.99 %); un origen de respaldo sería otro bucket en otra región.
  #checkov:skip=CKV2_AWS_47:La regla de Log4j es para Java; el backend es Node.js.
  #checkov:skip=CKV2_AWS_32:Sí tiene cabeceras de seguridad (política administrada SecurityHeadersPolicy); Checkov solo reconoce una creada en el código.
  enabled             = true
  default_root_object = "index.html"
  price_class         = "PriceClass_100" # puntos de presencia más baratos (Norteamérica y Europa); Perú se atiende desde EE. UU.
  web_acl_id          = aws_wafv2_web_acl.web.arn
  comment             = "${var.prefix} web"
  aliases             = local.con_dominio ? [var.dominio] : []

  origin {
    domain_name              = aws_s3_bucket.web.bucket_regional_domain_name
    origin_id                = "s3-web"
    origin_access_control_id = aws_cloudfront_origin_access_control.web.id
  }

  # La API HTTP pasa por CloudFront para que el WAF también la proteja. El secreto solo
  # viaja de CloudFront a API Gateway; las llamadas directas no lo conocen.
  origin {
    domain_name = var.api.domain
    origin_id   = "api"
    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
    custom_header {
      name  = "x-origen-cloudfront"
      value = var.api.secreto
    }
  }

  origin {
    domain_name              = var.grabaciones.domain
    origin_id                = "s3-grabaciones"
    origin_access_control_id = aws_cloudfront_origin_access_control.web.id
  }

  # /api/notes llega a API Gateway como /notes. No se almacena en caché porque los
  # datos dependen del usuario autenticado.
  ordered_cache_behavior {
    path_pattern               = "/api/*"
    target_origin_id           = "api"
    viewer_protocol_policy     = "https-only"
    allowed_methods            = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods             = ["GET", "HEAD"]
    cache_policy_id            = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad" # CachingDisabled
    origin_request_policy_id   = "b689b0a8-53d0-40ab-baf2-68738e2966ac" # AllViewerExceptHostHeader
    response_headers_policy_id = "67f7725c-6f97-4210-82d7-5512b31e9d03" # SecurityHeadersPolicy
    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.api.arn
    }
  }

  # Mismo dominio que la web: el navegador manda las cookies firmadas sin CORS
  ordered_cache_behavior {
    path_pattern               = "/ivs/*"
    target_origin_id           = "s3-grabaciones"
    viewer_protocol_policy     = "https-only"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    compress                   = true
    trusted_key_groups         = [var.grabaciones.key_group_id]
    cache_policy_id            = "658327ea-f89d-4fab-a63d-7e88639e58f6" # CachingOptimized
    response_headers_policy_id = "67f7725c-6f97-4210-82d7-5512b31e9d03" # SecurityHeadersPolicy
  }

  default_cache_behavior {
    target_origin_id       = "s3-web"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    compress               = true
    cache_policy_id        = "658327ea-f89d-4fab-a63d-7e88639e58f6" # política administrada CachingOptimized
    # Cabeceras de seguridad (HSTS, nosniff, X-Frame-Options...): política administrada SecurityHeadersPolicy
    response_headers_policy_id = "67f7725c-6f97-4210-82d7-5512b31e9d03"
    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.spa.arn
    }
  }

  restrictions {
    # Los usuarios son estudiantes en Perú
    geo_restriction {
      restriction_type = "whitelist"
      locations        = ["PE"]
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = !local.con_dominio
    acm_certificate_arn            = local.con_dominio ? aws_acm_certificate_validation.web[0].certificate_arn : null
    ssl_support_method             = local.con_dominio ? "sni-only" : null
    minimum_protocol_version       = local.con_dominio ? "TLSv1.2_2021" : null
  }
}

# ---------- Dominio propio (solo si se pasa var.dominio) ----------

locals {
  con_dominio = var.dominio != ""
}

data "aws_route53_zone" "this" {
  count = local.con_dominio ? 1 : 0
  name  = var.zona_dns
}

# CloudFront solo acepta certificados de us-east-1 (este módulo ya corre ahí)
resource "aws_acm_certificate" "web" {
  count             = local.con_dominio ? 1 : 0
  domain_name       = var.dominio
  validation_method = "DNS"
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_route53_record" "validacion" {
  for_each = local.con_dominio ? {
    for o in aws_acm_certificate.web[0].domain_validation_options : o.domain_name => o
  } : {}
  zone_id = data.aws_route53_zone.this[0].zone_id
  name    = each.value.resource_record_name
  type    = each.value.resource_record_type
  records = [each.value.resource_record_value]
  ttl     = 300
}

resource "aws_acm_certificate_validation" "web" {
  count                   = local.con_dominio ? 1 : 0
  certificate_arn         = aws_acm_certificate.web[0].arn
  validation_record_fqdns = [for r in aws_route53_record.validacion : r.fqdn]
}

resource "aws_route53_record" "web" {
  for_each = local.con_dominio ? toset(["A", "AAAA"]) : toset([])
  zone_id  = data.aws_route53_zone.this[0].zone_id
  name     = var.dominio
  type     = each.key
  alias {
    name                   = aws_cloudfront_distribution.web.domain_name
    zone_id                = aws_cloudfront_distribution.web.hosted_zone_id
    evaluate_target_health = false
  }
}

# La SPA resuelve sus rutas sin extensión en index.html. Hacerlo antes de ir al origen
# conserva los 403 y 404 verdaderos de /api/* para el navegador.
resource "aws_cloudfront_function" "spa" {
  name    = "${var.prefix}-spa"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = <<-JS
    function handler(event) {
      var request = event.request;
      if (request.uri.indexOf('.') === -1) request.uri = '/index.html';
      return request;
    }
  JS
}

# API Gateway no conoce el prefijo público /api.
resource "aws_cloudfront_function" "api" {
  name    = "${var.prefix}-api"
  runtime = "cloudfront-js-2.0"
  publish = true
  code    = <<-JS
    function handler(event) {
      var request = event.request;
      request.uri = request.uri.replace(/^\/api/, '') || '/';
      return request;
    }
  JS
}

# Solo esta distribución de CloudFront puede leer el bucket
data "aws_iam_policy_document" "web" {
  statement {
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.web.arn}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"
      values   = [aws_cloudfront_distribution.web.arn]
    }
  }

  # Nadie entra sin HTTPS (Security Hub S3.5). CloudFront no se ve afectado: con
  # redirect-to-https le pide a S3 siempre por HTTPS, igual que el visitante.
  statement {
    sid       = "SoloHttps"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.web.arn, "${aws_s3_bucket.web.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "web" {
  bucket = aws_s3_bucket.web.id
  policy = data.aws_iam_policy_document.web.json
}

output "bucket_name" {
  value = aws_s3_bucket.web.bucket
}

output "distribution_arn" {
  value = aws_cloudfront_distribution.web.arn
}

output "distribution_id" {
  value = aws_cloudfront_distribution.web.id
}

output "url" {
  value = local.con_dominio ? "https://${var.dominio}" : "https://${aws_cloudfront_distribution.web.domain_name}"
}
