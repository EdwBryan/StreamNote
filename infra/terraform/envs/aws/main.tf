# Entorno AWS (us-east-1). Un solo código para dev, qa y prod: cambia el archivo .tfvars
# y la llave del estado. Reutiliza los módulos del entorno local y agrega lo que en local
# se emula: red para Aurora, Aurora, Lambda + API Gateway, Cognito, Scheduler y la web.
#
#   terraform init -backend-config=backend.hcl   (copia backend.hcl.example)
#   terraform plan -var-file=dev.tfvars
#
# Lo aplica el pipeline (.github/workflows/deploy.yml): development → dev y main → prod, los dos
# con aprobación. qa no despliega. destroy.yml borra el ambiente que se elija.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # El bucket y la llave se pasan en "terraform init" (-backend-config), así el mismo
  # código sirve para los tres ambientes sin pisar el estado de otro.
  backend "s3" {
    region       = "us-east-1"
    use_lockfile = true # bloqueo nativo: dos despliegues a la vez no pueden romper el estado
  }
}

# Etiquetas de costo (FinOps, «informar»): todo recurso lleva proyecto, entorno y servicio.
# Cada módulo recibe su propio proveedor con su «servicio», así los recursos nuevos la heredan
# solos. Cost Explorer y los presupuestos separan el gasto con estas etiquetas.
locals {
  etiquetas = { proyecto = "streamnote", entorno = var.stage }
}

provider "aws" {
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "plataforma" }) # lo que está en este archivo y no en un módulo
  }
}

provider "aws" {
  alias  = "red"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "red" })
  }
}

provider "aws" {
  alias  = "web"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "web" })
  }
}

provider "aws" {
  alias  = "mensajeria"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "mensajeria" })
  }
}

provider "aws" {
  alias  = "almacenamiento"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "almacenamiento" })
  }
}

provider "aws" {
  alias  = "notificaciones"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "notificaciones" })
  }
}

provider "aws" {
  alias  = "base_de_datos"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "base-de-datos" })
  }
}

provider "aws" {
  alias  = "respaldos"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "respaldos" })
  }
}

provider "aws" {
  alias  = "api"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "api" })
  }
}

provider "aws" {
  alias  = "monitoreo"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "monitoreo" })
  }
}

provider "aws" {
  alias  = "video"
  region = "us-east-1"
  default_tags {
    tags = merge(local.etiquetas, { servicio = "video" })
  }
}

variable "stage" {
  description = "dev, qa o prod"
  type        = string
}

variable "auth_mode" {
  description = "cognito (qa/prod) o local (solo dev, mientras el login con Cognito no esté en la web)"
  type        = string
  default     = "cognito"
  validation {
    condition     = contains(["cognito", "local"], var.auth_mode)
    error_message = "auth_mode debe ser cognito o local."
  }
}

variable "dominio" {
  description = "Dominio propio comprado en Route 53 (variable DOMINIO de GitHub); vacío = el link de CloudFront"
  type        = string
  default     = ""
}

variable "is_prod" {
  description = "Activa protecciones de producción (no borrar la base, conservar buckets)"
  type        = bool
  default     = false
}

variable "db_with_reader" {
  description = "Lector de Aurora en otra zona (RNF-04)"
  type        = bool
  default     = true
}

variable "db_min_acu" {
  description = "Mínimo de Aurora. 0 = se pausa sola y tarda ~15 s en despertar"
  type        = number
  default     = 0
}

variable "db_max_acu" {
  description = "Máximo de Aurora. Con 1 400 usuarios, 4 ACU llegó al 100 % de CPU (prueba de capacidad del 08/12)"
  type        = number
  default     = 4
}

variable "backup_retention_days" {
  description = "Días que AWS Backup guarda cada copia"
  type        = number
  default     = 730
}

variable "vapid_public_key" {
  description = "Llave pública VAPID de Web Push (secreto VAPID_PUBLIC_KEY de GitHub); vacío = sin Web Push"
  type        = string
  default     = ""
}

variable "vapid_private_key" {
  description = "Llave privada VAPID de Web Push (secreto VAPID_PRIVATE_KEY de GitHub)"
  type        = string
  default     = ""
  sensitive   = true
}

variable "alert_email" {
  description = "Correo que recibe las alarmas (secreto ALERT_EMAIL de GitHub)"
  type        = string
  default     = ""
  sensitive   = true
}

data "aws_caller_identity" "me" {}

locals {
  prefix = "streamnote-${var.stage}"
  # Los nombres de bucket son únicos en todo el mundo: se les agrega el número de cuenta
  bucket_prefix = "streamnote-${var.stage}-${data.aws_caller_identity.me.account_id}"
}

module "network" {
  source    = "../../modules/network"
  providers = { aws = aws.red }
  prefix    = local.prefix
}

module "web" {
  source        = "../../modules/web"
  providers     = { aws = aws.web }
  prefix        = local.bucket_prefix
  force_destroy = !var.is_prod
  grabaciones   = { domain = module.storage.bucket_domain, key_group_id = module.video.cloudfront_key_group_id }
  # prod usa el dominio tal cual; los demás ambientes, un subdominio (dev.<dominio>)
  zona_dns = var.dominio
  dominio  = var.dominio == "" ? "" : (var.stage == "prod" ? var.dominio : "${var.stage}.${var.dominio}")
  api      = { domain = replace(module.api.api_url, "https://", ""), secreto = random_password.origen.result }
}

module "messaging" {
  source    = "../../modules/messaging"
  providers = { aws = aws.mensajeria }
  prefix    = local.prefix
}

module "storage" {
  source         = "../../modules/storage"
  providers      = { aws = aws.almacenamiento }
  prefix         = local.bucket_prefix
  force_destroy  = !var.is_prod
  cloudfront_arn = module.web.distribution_arn
}

module "video" {
  source           = "../../modules/video"
  providers        = { aws = aws.video }
  prefix           = local.prefix
  bucket_name      = module.storage.bucket_name
  media_jobs_queue = { arn = module.messaging.queue_arns["media-jobs"], url = module.messaging.queue_urls["media-jobs"] }
}

resource "aws_s3_bucket_cors_configuration" "archivos" {
  bucket = module.storage.bucket_name
  cors_rule {
    allowed_methods = ["PUT"]
    allowed_origins = [module.web.url]
    allowed_headers = ["*"]
    max_age_seconds = 3000
  }
}

module "notifications" {
  source    = "../../modules/notifications"
  providers = { aws = aws.notificaciones }
  prefix    = local.prefix
}

module "social" {
  source    = "../../modules/social"
  providers = { aws = aws.notificaciones }
  prefix    = local.prefix
}

# Llaves VAPID de Web Push (diagrama: Parameter Store). Solo se crean si el pipeline las recibe.
resource "aws_ssm_parameter" "vapid_publica" {
  #checkov:skip=CKV2_AWS_34:Es la llave pública: la recibe cualquier navegador, así que cifrarla no protege nada.
  count = var.vapid_public_key == "" ? 0 : 1
  name  = "${local.prefix}-vapid-publica"
  type  = "String"
  value = var.vapid_public_key
}
resource "aws_ssm_parameter" "vapid_privada" {
  #checkov:skip=CKV_AWS_337:Cifrada con la llave de AWS (aws/ssm); una llave propia cuesta 1 USD al mes.
  count = var.vapid_private_key == "" ? 0 : 1
  name  = "${local.prefix}-vapid-privada"
  type  = "SecureString"
  value = var.vapid_private_key
}

module "database" {
  source              = "../../modules/database"
  providers           = { aws = aws.base_de_datos }
  prefix              = local.prefix
  vpc_id              = module.network.vpc_id
  subnet_ids          = module.network.private_subnet_ids
  with_reader         = var.db_with_reader
  min_acu             = var.db_min_acu
  max_acu             = var.db_max_acu
  deletion_protection = var.is_prod
}

module "backup" {
  source         = "../../modules/backup"
  providers      = { aws = aws.respaldos }
  prefix         = local.prefix
  resource_arns  = [module.database.cluster_arn, module.notifications.table_arn, module.social.table_arn]
  force_destroy  = !var.is_prod
  retention_days = var.backup_retention_days
}

# Firma de los tokens del login de desarrollo (solo se usa con auth_mode = local).
# Terraform la genera y la guarda en el estado: nunca está escrita en el repo.
resource "random_password" "jwt" {
  length  = 48
  special = false
}

# Solo CloudFront envía este valor al origen de la API. Se mantiene en el estado de
# Terraform y en la configuración de Lambda, ambos restringidos al rol de despliegue.
resource "random_password" "origen" {
  length  = 48
  special = false
}

# ---------- Cognito (inicio de sesión; el proveedor de Google se agrega con sus credenciales) ----------
resource "aws_cognito_user_pool" "this" {
  name                     = "${local.prefix}-users"
  tags                     = { servicio = "identidad" }
  auto_verified_attributes = ["email"]
  username_attributes      = ["email"]
}

resource "aws_cognito_user_pool_client" "web" {
  name                                 = "${local.prefix}-web"
  user_pool_id                         = aws_cognito_user_pool.this.id
  generate_secret                      = false
  allowed_oauth_flows_user_pool_client = true
  allowed_oauth_flows                  = ["code"]
  allowed_oauth_scopes                 = ["openid", "email", "profile"]
  supported_identity_providers         = ["COGNITO"] # agregar "Google" al configurar el IdP
  callback_urls                        = [module.web.url]
  logout_urls                          = [module.web.url]

  # El token de identidad dura 12 horas (por defecto 1): la sesión no se corta en plena clase
  id_token_validity = 12
  token_validity_units {
    id_token = "hours"
  }
}

# Página de inicio de sesión que aloja Cognito (hosted UI clásica, sin diseño propio).
# El prefijo es único por región entre todas las cuentas de AWS: si ya está tomado, cámbialo.
resource "aws_cognito_user_pool_domain" "this" {
  domain                = "${local.prefix}-upao"
  user_pool_id          = aws_cognito_user_pool.this.id
  managed_login_version = 1
}

# ---------- EventBridge Scheduler: deja los recordatorios en la cola de eventos ----------
data "aws_iam_policy_document" "scheduler_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "${local.prefix}-scheduler"
  tags               = { servicio = "notificaciones" } # los recordatorios terminan como avisos
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume.json
}

resource "aws_iam_role_policy" "scheduler" {
  name = "${local.prefix}-scheduler"
  role = aws_iam_role.scheduler.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sqs:SendMessage", Resource = module.messaging.queue_arns["domain-events"] }]
  })
}

module "api" {
  source             = "../../modules/api"
  providers          = { aws = aws.api }
  prefix             = local.prefix
  bundle_dir         = "${path.root}/../../../../backend/dist/lambda"
  queue_arns         = module.messaging.queue_arns
  event_bus_arn      = module.messaging.event_bus_arn
  bucket_arn         = module.storage.bucket_arn
  table_arn          = module.notifications.table_arn
  db_cluster_arn     = module.database.cluster_arn
  db_secret_arn      = module.database.secret_arn
  scheduler_role_arn = aws_iam_role.scheduler.arn
  # La web llama a /api bajo su mismo dominio; no requiere CORS.
  web_origins          = []
  stage                = var.stage
  jwt_issuer           = var.auth_mode == "cognito" ? "https://${aws_cognito_user_pool.this.endpoint}" : ""
  jwt_audience         = [aws_cognito_user_pool_client.web.id]
  social_table_arn     = module.social.table_arn
  vapid_parameter_arns = concat(aws_ssm_parameter.vapid_publica[*].arn, aws_ssm_parameter.vapid_privada[*].arn)
  video = {
    recording_configuration_arn = module.video.recording_configuration_arn
    arn_canales                 = module.video.arn_canales
    arn_claves                  = module.video.arn_claves
    arn_salas                   = module.video.arn_salas
    parameter_arns              = module.video.parameter_arns
  }
  environment = {
    STAGE                     = var.stage
    AUTH_MODE                 = var.auth_mode
    COGNITO_ISSUER            = "https://${aws_cognito_user_pool.this.endpoint}"
    COGNITO_CLIENT_ID         = aws_cognito_user_pool_client.web.id
    JWT_SECRET                = random_password.jwt.result
    ORIGEN_SECRETO            = random_password.origen.result
    DB_DRIVER                 = "data-api"
    DB_CLUSTER_ARN            = module.database.cluster_arn
    DB_SECRET_ARN             = module.database.secret_arn
    NOTE_WRITES_QUEUE_URL     = module.messaging.queue_urls["note-writes"]
    DOMAIN_EVENTS_QUEUE_URL   = module.messaging.queue_urls["domain-events"]
    PUSH_DELIVERIES_QUEUE_URL = module.messaging.queue_urls["push-deliveries"]
    MEDIA_JOBS_QUEUE_URL      = module.messaging.queue_urls["media-jobs"]
    EVENT_BUS_NAME            = module.messaging.event_bus_name
    RECORDINGS_BUCKET         = module.storage.bucket_name
    NOTIFICATIONS_TABLE       = module.notifications.table_name
    SCHEDULER_MODE            = "eventbridge"
    SCHEDULER_TARGET_ARN      = module.messaging.queue_arns["domain-events"]
    SCHEDULER_ROLE_ARN        = aws_iam_role.scheduler.arn
    MEDIA_PROVIDER            = "ivs"
    IVS_PREFIX                = local.prefix
    IVS_TAGS                  = jsonencode(merge(local.etiquetas, { servicio = "video" }))
    IVS_RECORDING_CONFIG      = module.video.recording_configuration_arn
    IVS_PLAYBACK_KEY_PARAM    = module.video.llave_reproduccion_param
    RECORDINGS_KEY_PARAM      = module.video.llave_grabaciones_param
    RECORDINGS_KEY_PAIR_ID    = module.video.cloudfront_key_pair_id
    REALTIME_MODE             = "websocket"
    EMULATE_S3_LIFECYCLE      = "false"
    WEB_ORIGIN                = module.web.url
    SOCIAL_TABLE              = module.social.table_name
    VAPID_PUBLIC_PARAM        = var.vapid_public_key == "" ? "" : aws_ssm_parameter.vapid_publica[0].name
    VAPID_PRIVATE_PARAM       = var.vapid_private_key == "" ? "" : aws_ssm_parameter.vapid_privada[0].name
    PUSH_SUBJECT              = module.web.url

  }
}

module "monitoring" {
  source         = "../../modules/monitoring"
  providers      = { aws = aws.monitoreo }
  prefix         = local.prefix
  api_id         = module.api.api_id
  ws_api_id      = module.api.ws_api_id
  db_cluster_arn = module.database.cluster_arn
  dlq_names      = module.messaging.dlq_names
  function_names = module.api.function_names
  alert_email    = var.alert_email
  # Dashboard
  api_log_group   = module.api.log_group_name
  distribution_id = module.web.distribution_id
  table_names     = { social = module.social.table_name, avisos = module.notifications.table_name }
}

# ---------- Salidas que usa el pipeline ----------
output "api_url" {
  value = module.api.api_url
}

output "ws_url" {
  value = module.api.ws_url
}

output "dashboard_url" {
  value = module.monitoring.dashboard_url
}

# La usa el pipeline para verificar el origen y los operadores autorizados para k6.
output "origen_secreto" {
  value     = random_password.origen.result
  sensitive = true
}

output "web_url" {
  value = module.web.url
}

output "web_bucket" {
  value = module.web.bucket_name
}

output "cloudfront_id" {
  value = module.web.distribution_id
}

output "db_cluster_arn" {
  value = module.database.cluster_arn
}

output "db_secret_arn" {
  value = module.database.secret_arn
}

output "cognito_user_pool_id" {
  value = aws_cognito_user_pool.this.id
}

output "cognito_client_id" {
  value = aws_cognito_user_pool_client.web.id
}

# Dirección de la página de inicio de sesión (la web la recibe al compilarse)
output "cognito_domain" {
  value = "${aws_cognito_user_pool_domain.this.domain}.auth.us-east-1.amazoncognito.com"
}

output "auth_mode" {
  value = var.auth_mode
}
