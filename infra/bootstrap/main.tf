# Se aplica UNA vez a mano. Crea lo que el pipeline necesita para entrar a AWS y guardar el estado.
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
  # Etiquetas de costo: el bootstrap es de todos los ambientes (rol del pipeline y bucket del estado)
  default_tags {
    tags = { proyecto = "streamnote", entorno = "compartido", servicio = "pipeline" }
  }
}

data "aws_caller_identity" "me" {}

locals {
  region       = "us-east-1"
  account      = data.aws_caller_identity.me.account_id
  state_bucket = aws_s3_bucket.tfstate.bucket
  # Un rol por ambiente: solo toca streamnote-<ambiente>-* y su llave del estado.
  # GitHub firma el "sub" con los IDs de la cuenta y del repo (formato inmutable):
  # aunque alguien cree otro repo con el mismo nombre, sus IDs no coinciden.
  ambientes = {
    for a in ["dev", "qa", "prod"] : a => {
      prefix     = "streamnote-${a}"
      state_key  = "lab09/${a}/terraform.tfstate"
      github_sub = "repo:EdwBryan@268266098/StreamNote@1435819305:environment:${a}"
    }
  }
}

# 1) Bucket del estado de Terraform (el número de cuenta lo hace único)
resource "aws_s3_bucket" "tfstate" {
  #checkov:skip=CKV_AWS_145:Cifrado SSE-S3 (AES-256); con KMS el rol del pipeline también necesitaría permisos sobre la llave.
  #checkov:skip=CKV_AWS_18:Un bucket de logs de acceso no está en el diagrama; solo el rol del pipeline puede leer el estado.
  #checkov:skip=CKV2_AWS_62:Nada reacciona a los cambios del estado.
  #checkov:skip=CKV_AWS_144:Una sola región por diseño; el estado tiene versionado para recuperarlo.
  bucket = "streamnote-tfstate-${data.aws_caller_identity.me.account_id}"

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled" # si el estado se daña, se recupera una versión anterior
  }
}

# Las versiones viejas del estado se borran a los 90 días
resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  bucket     = aws_s3_bucket.tfstate.id
  depends_on = [aws_s3_bucket_versioning.tfstate]

  rule {
    id     = "versiones-viejas"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true # el estado puede tener secretos: nunca público
}

# 2) AWS confía en los tokens que firma GitHub Actions
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# 3) Rol que asume el pipeline, solo desde el environment de su ambiente en nuestro repo (sin comodines)
data "aws_iam_policy_document" "trust" {
  for_each = local.ambientes
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [each.value.github_sub]
    }
  }
}

resource "aws_iam_role" "github_deploy" {
  for_each           = local.ambientes
  name               = "lab09-github-actions-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.trust[each.key].json
}

# 4) Mínimo privilegio: solo lo que el stack de cada ambiente crea, acotado por ARN donde la API lo permite.
#    Va en varias políticas porque una administrada admite como máximo 6144 caracteres.
data "aws_iam_policy_document" "deploy_app" {
  for_each = local.ambientes
  #checkov:skip=CKV_AWS_356:Crear un pool de Cognito, consultar su dominio, consultar un mapping de cola ya borrado y entregar logs de API Gateway no aceptan ARN; esas acciones van con "*".
  # --- Estado de Terraform: solo la llave del laboratorio y su lock ---
  statement {
    sid       = "StateList"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.state_bucket}"]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["lab09/${each.key}/*"]
    }
  }
  statement {
    sid       = "StateObject"
    actions   = ["s3:GetObject", "s3:PutObject"]
    resources = ["arn:aws:s3:::${local.state_bucket}/${each.value.state_key}"]
  }
  statement {
    sid       = "StateLock"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${local.state_bucket}/${each.value.state_key}.tflock"]
  }

  # --- IAM: roles de ejecución del stack ---
  statement {
    sid       = "PassLambdaRole"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${local.account}:role/${each.value.prefix}-lambda*"] # un rol por dominio
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["lambda.amazonaws.com"]
    }
  }
  statement {
    sid = "StackRoles"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:GetRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
      "iam:TagRole", "iam:UntagRole", "iam:ListRoleTags",
      "iam:PutRolePolicy", "iam:GetRolePolicy", "iam:DeleteRolePolicy", "iam:ListRolePolicies",
      "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole",
    ]
    resources = ["arn:aws:iam::${local.account}:role/${each.value.prefix}-*"]
  }
  # Solo se pueden adjuntar la de logs de Lambda y la de AWS Backup: nunca una política amplia
  statement {
    sid       = "StackRolesAttach"
    actions   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
    resources = ["arn:aws:iam::${local.account}:role/${each.value.prefix}-*"]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values = [
        "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole",
        "arn:aws:iam::aws:policy/service-role/AWSBackupServiceRolePolicyForBackup",
      ]
    }
  }
  statement {
    sid       = "RdsServiceLinkedRole"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:aws:iam::${local.account}:role/aws-service-role/rds.amazonaws.com/*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["rds.amazonaws.com"]
    }
  }

  # --- Lambda ---
  statement {
    sid = "LambdaFunctions"
    actions = [
      "lambda:CreateFunction", "lambda:DeleteFunction", "lambda:GetFunction", "lambda:GetFunctionConfiguration",
      "lambda:UpdateFunctionCode", "lambda:UpdateFunctionConfiguration", "lambda:ListVersionsByFunction",
      "lambda:GetFunctionCodeSigningConfig", "lambda:GetPolicy", "lambda:AddPermission", "lambda:RemovePermission",
      "lambda:TagResource", "lambda:UntagResource", "lambda:ListTags",
      "lambda:PutFunctionConcurrency", "lambda:DeleteFunctionConcurrency", "lambda:GetFunctionConcurrency", # tope por Lambda
    ]
    resources = ["arn:aws:lambda:${local.region}:${local.account}:function:${each.value.prefix}-*"]
  }
  # Crear/cambiar/borrar colas → Lambda solo hacia funciones del stack
  statement {
    sid       = "LambdaEventSourceMappings"
    actions   = ["lambda:CreateEventSourceMapping", "lambda:UpdateEventSourceMapping", "lambda:DeleteEventSourceMapping"]
    resources = ["*"]
    condition {
      test     = "ArnLike"
      variable = "lambda:FunctionArn"
      values   = ["arn:aws:lambda:${local.region}:${local.account}:function:${each.value.prefix}-*"]
    }
  }
  statement {
    sid       = "LambdaEventSourceMappingsRead"
    actions   = ["lambda:GetEventSourceMapping", "lambda:ListTags", "lambda:TagResource", "lambda:UntagResource"]
    resources = ["arn:aws:lambda:${local.region}:${local.account}:event-source-mapping:*"]
  }
  # Al borrar, Terraform espera a que el mapping desaparezca; ya borrado, Lambda pide el permiso sobre "*"
  statement {
    sid       = "LambdaEventSourceMappingsGet"
    actions   = ["lambda:GetEventSourceMapping"]
    resources = ["*"] # solo lectura
  }

  # --- CloudWatch Logs: grupos que crea Lambda para las funciones del stack ---
  statement {
    sid       = "LogsDescribe"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["arn:aws:logs:${local.region}:${local.account}:log-group:*"]
  }
  statement {
    sid = "LogsStack"
    actions = [
      "logs:CreateLogGroup", "logs:DeleteLogGroup", "logs:PutRetentionPolicy",
      "logs:TagResource", "logs:UntagResource", "logs:ListTagsForResource",
    ]
    resources = [
      "arn:aws:logs:${local.region}:${local.account}:log-group:/aws/lambda/${each.value.prefix}-*",
      "arn:aws:logs:${local.region}:${local.account}:log-group:/aws/apigateway/${each.value.prefix}-*",
      "arn:aws:logs:${local.region}:${local.account}:log-group:/aws/rds/cluster/${each.value.prefix}-*",
    ]
  }
  # API Gateway exige estos permisos para mandar sus logs de acceso a CloudWatch
  statement {
    sid = "LogsEntregaApi"
    actions = [
      "logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery", "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries", "logs:PutResourcePolicy", "logs:DescribeResourcePolicies",
    ]
    resources = ["*"]
  }

  # --- API Gateway HTTP API (los ARN usan IDs aleatorios: se acota a la región) ---
  statement {
    sid = "ApiGateway"
    actions = [
      "apigateway:GET", "apigateway:POST", "apigateway:PUT", "apigateway:PATCH", "apigateway:DELETE",
      "apigateway:TagResource", "apigateway:UntagResource",
    ]
    resources = [
      "arn:aws:apigateway:${local.region}::/apis",
      "arn:aws:apigateway:${local.region}::/apis/*",
      "arn:aws:apigateway:${local.region}::/tags/*",
    ]
  }

  # --- Cognito ---
  statement {
    sid       = "CognitoCreatePool"
    actions   = ["cognito-idp:CreateUserPool"]
    resources = ["*"] # la API no admite ARN al crear
  }
  statement {
    sid = "CognitoPools"
    actions = [
      "cognito-idp:DescribeUserPool", "cognito-idp:UpdateUserPool", "cognito-idp:DeleteUserPool",
      "cognito-idp:GetUserPoolMfaConfig", "cognito-idp:SetUserPoolMfaConfig",
      "cognito-idp:CreateUserPoolClient", "cognito-idp:DescribeUserPoolClient",
      "cognito-idp:UpdateUserPoolClient", "cognito-idp:DeleteUserPoolClient",
      "cognito-idp:CreateUserPoolDomain", "cognito-idp:UpdateUserPoolDomain", "cognito-idp:DeleteUserPoolDomain",
      "cognito-idp:TagResource", "cognito-idp:UntagResource", "cognito-idp:ListTagsForResource",
    ]
    resources = ["arn:aws:cognito-idp:${local.region}:${local.account}:userpool/*"]
  }
  # Dominio de la página de inicio de sesión: consultarlo solo recibe el nombre del dominio
  statement {
    sid       = "CognitoDescribeDomain"
    actions   = ["cognito-idp:DescribeUserPoolDomain"]
    resources = ["*"] # la API no admite ARN (solo lectura)
  }
}

data "aws_iam_policy_document" "deploy_datos" {
  for_each = local.ambientes
  #checkov:skip=CKV_AWS_356:Las lecturas de EC2 (Describe*) y crear la VPC no aceptan ARN; crear va limitado a la región con una condición.
  # --- Aurora (RDS), su secreto y la Data API de las migraciones ---
  # Al crear el cluster, Terraform revisa si pertenece a un cluster global (solo lectura)
  statement {
    sid       = "RdsGlobalClusters"
    actions   = ["rds:DescribeGlobalClusters"]
    resources = ["arn:aws:rds::${local.account}:global-cluster:*"]
  }
  statement {
    sid = "Rds"
    actions = [
      "rds:CreateDBCluster", "rds:ModifyDBCluster", "rds:DeleteDBCluster", "rds:DescribeDBClusters",
      "rds:CreateDBInstance", "rds:ModifyDBInstance", "rds:DeleteDBInstance", "rds:DescribeDBInstances",
      "rds:CreateDBSubnetGroup", "rds:ModifyDBSubnetGroup", "rds:DeleteDBSubnetGroup", "rds:DescribeDBSubnetGroups",
      "rds:AddTagsToResource", "rds:RemoveTagsFromResource", "rds:ListTagsForResource",
      "rds:EnableHttpEndpoint", "rds:DisableHttpEndpoint",
      # aviso de cambio de zona de Aurora (RNF-04)
      "rds:CreateEventSubscription", "rds:ModifyEventSubscription", "rds:DeleteEventSubscription", "rds:DescribeEventSubscriptions",
    ]
    resources = [
      "arn:aws:rds:${local.region}:${local.account}:cluster:${each.value.prefix}-db",
      "arn:aws:rds:${local.region}:${local.account}:es:${each.value.prefix}-failover",
      "arn:aws:rds:${local.region}:${local.account}:db:${each.value.prefix}-db-*",
      "arn:aws:rds:${local.region}:${local.account}:subgrp:${each.value.prefix}-db",
      # grupos de parámetros y opciones por defecto que RDS asocia al crear
      "arn:aws:rds:${local.region}:${local.account}:cluster-pg:default.*",
      "arn:aws:rds:${local.region}:${local.account}:pg:default.*",
      "arn:aws:rds:${local.region}:${local.account}:og:default:*",
    ]
  }
  statement {
    sid = "RdsData"
    actions = [
      "rds-data:ExecuteStatement", "rds-data:BatchExecuteStatement",
      "rds-data:BeginTransaction", "rds-data:CommitTransaction", "rds-data:RollbackTransaction",
    ]
    resources = ["arn:aws:rds:${local.region}:${local.account}:cluster:${each.value.prefix}-db"]
  }
  # RDS crea y rota el secreto de la contraseña maestra (manage_master_user_password) con los permisos de quien despliega
  statement {
    sid = "RdsSecret"
    actions = [
      "secretsmanager:CreateSecret", "secretsmanager:DeleteSecret", "secretsmanager:DescribeSecret",
      "secretsmanager:GetSecretValue", "secretsmanager:RotateSecret", "secretsmanager:TagResource",
    ]
    resources = ["arn:aws:secretsmanager:${local.region}:${local.account}:secret:rds!*"]
  }
  # Llaves administradas por AWS (aws/rds, aws/secretsmanager): solo a través de esos servicios
  statement {
    sid       = "KmsViaRds"
    actions   = ["kms:DescribeKey", "kms:CreateGrant", "kms:Decrypt", "kms:GenerateDataKey"]
    resources = ["arn:aws:kms:${local.region}:${local.account}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["rds.${local.region}.amazonaws.com", "secretsmanager.${local.region}.amazonaws.com"]
    }
  }

  # --- Red de Aurora (VPC, subredes, SG). Las lecturas de EC2 no admiten ARN ---
  statement {
    sid = "Ec2Describe"
    # Al crear la VPC, Terraform también lee sus tablas de rutas y ACL por defecto
    actions   = ["ec2:Describe*"]
    resources = ["*"]
  }
  statement {
    sid       = "Ec2Create"
    actions   = ["ec2:CreateVpc", "ec2:CreateSubnet", "ec2:CreateSecurityGroup"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [local.region]
    }
  }
  statement {
    sid       = "Ec2TagOnCreate"
    actions   = ["ec2:CreateTags"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "ec2:CreateAction"
      values   = ["CreateVpc", "CreateSubnet", "CreateSecurityGroup"]
    }
  }
  # Cambiar o borrar solo lo que tiene los tags por defecto del stack de dev
  statement {
    sid = "Ec2StackResources"
    actions = [
      "ec2:ModifyVpcAttribute", "ec2:DeleteVpc", "ec2:ModifySubnetAttribute", "ec2:DeleteSubnet",
      "ec2:DeleteSecurityGroup", "ec2:AuthorizeSecurityGroupEgress", "ec2:RevokeSecurityGroupEgress",
      "ec2:RevokeSecurityGroupIngress", "ec2:CreateTags", "ec2:DeleteTags",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/proyecto"
      values   = ["streamnote"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/entorno"
      values   = [each.key]
    }
  }

  # --- SQS ---
  statement {
    sid = "Sqs"
    actions = [
      "sqs:CreateQueue", "sqs:DeleteQueue", "sqs:GetQueueAttributes", "sqs:SetQueueAttributes", "sqs:GetQueueUrl",
      "sqs:ListQueueTags", "sqs:TagQueue", "sqs:UntagQueue", "sqs:ListDeadLetterSourceQueues",
    ]
    resources = ["arn:aws:sqs:${local.region}:${local.account}:${each.value.prefix}-*"]
  }

  # --- EventBridge ---
  statement {
    sid = "EventBridge"
    actions = [
      "events:CreateEventBus", "events:DeleteEventBus", "events:DescribeEventBus", "events:UpdateEventBus",
      "events:PutRule", "events:DeleteRule", "events:DescribeRule", "events:EnableRule", "events:DisableRule",
      "events:PutTargets", "events:RemoveTargets", "events:ListTargetsByRule",
      "events:TagResource", "events:UntagResource", "events:ListTagsForResource",
    ]
    resources = [
      "arn:aws:events:${local.region}:${local.account}:event-bus/${each.value.prefix}-*",
      "arn:aws:events:${local.region}:${local.account}:rule/${each.value.prefix}-*/${each.value.prefix}-*",
    ]
  }

  # --- DynamoDB ---
  statement {
    sid = "DynamoDb"
    actions = [
      "dynamodb:CreateTable", "dynamodb:DeleteTable", "dynamodb:DescribeTable", "dynamodb:UpdateTable",
      "dynamodb:DescribeContinuousBackups", "dynamodb:UpdateContinuousBackups",
      "dynamodb:DescribeTimeToLive", "dynamodb:UpdateTimeToLive",
      "dynamodb:ListTagsOfResource", "dynamodb:TagResource", "dynamodb:UntagResource",
    ]
    resources = ["arn:aws:dynamodb:${local.region}:${local.account}:table/${each.value.prefix}-*"]
  }

  # --- S3 de la app (web y grabaciones: streamnote-<ambiente>-<cuenta>-*) ---
  statement {
    sid = "AppBuckets"
    actions = [
      "s3:CreateBucket", "s3:DeleteBucket", "s3:ListBucket", "s3:ListBucketVersions",
      "s3:GetBucket*", "s3:PutBucketPolicy", "s3:DeleteBucketPolicy", "s3:PutBucketPublicAccessBlock",
      "s3:PutBucketTagging", "s3:PutBucketCORS", "s3:GetAccelerateConfiguration", "s3:GetLifecycleConfiguration",
      "s3:PutLifecycleConfiguration", "s3:GetReplicationConfiguration",
      "s3:GetEncryptionConfiguration", "s3:PutEncryptionConfiguration", "s3:PutBucketVersioning",
    ]
    resources = ["arn:aws:s3:::${each.value.prefix}-*"]
  }
  # aws s3 sync --delete publica la web; force_destroy vacía los buckets en dev
  statement {
    sid       = "AppObjects"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion"]
    resources = ["arn:aws:s3:::${each.value.prefix}-*/*"]
  }

  # --- CloudFront (global; los ARN usan IDs aleatorios: se acota a la cuenta) ---
  statement {
    sid = "CloudFront"
    actions = [
      "cloudfront:CreateDistribution", "cloudfront:GetDistribution", "cloudfront:GetDistributionConfig",
      "cloudfront:UpdateDistribution", "cloudfront:DeleteDistribution",
      "cloudfront:TagResource", "cloudfront:UntagResource", "cloudfront:ListTagsForResource",
      "cloudfront:CreateInvalidation", "cloudfront:GetInvalidation",
    ]
    resources = ["arn:aws:cloudfront::${local.account}:distribution/*"]
  }
  statement {
    sid = "CloudFrontOac"
    actions = [
      "cloudfront:CreateOriginAccessControl", "cloudfront:GetOriginAccessControl",
      "cloudfront:UpdateOriginAccessControl", "cloudfront:DeleteOriginAccessControl",
    ]
    resources = ["arn:aws:cloudfront::${local.account}:origin-access-control/*"]
  }
  statement {
    sid = "CloudFrontFunciones"
    actions = [
      "cloudfront:CreateFunction", "cloudfront:DescribeFunction", "cloudfront:GetFunction",
      "cloudfront:UpdateFunction", "cloudfront:PublishFunction", "cloudfront:DeleteFunction",
      "cloudfront:TagResource", "cloudfront:UntagResource", "cloudfront:ListTagsForResource", # etiquetas del proyecto
    ]
    resources = ["arn:aws:cloudfront::${local.account}:function/${each.value.prefix}-*"]
  }
  statement {
    sid       = "CloudFrontCabeceras"
    actions   = ["cloudfront:GetResponseHeadersPolicy"]
    resources = ["arn:aws:cloudfront::${local.account}:response-headers-policy/*"]
  }
}

# Video en vivo: Amazon IVS, el aviso de fin de grabación y las llaves de CloudFront.
# Los ID de IVS son aleatorios: se acota a la cuenta y los nombres llevan el prefijo del ambiente.
data "aws_iam_policy_document" "deploy_video" {
  for_each = local.ambientes
  #checkov:skip=CKV_AWS_356:Listar canales y salas de IVS y manejar llaves de CloudFront no aceptan ARN; esas acciones van con "*".

  statement {
    sid = "Ivs"
    actions = [
      "ivs:CreateRecordingConfiguration", "ivs:GetRecordingConfiguration", "ivs:DeleteRecordingConfiguration",
      "ivs:ImportPlaybackKeyPair", "ivs:GetPlaybackKeyPair", "ivs:DeletePlaybackKeyPair",
      "ivs:TagResource", "ivs:UntagResource", "ivs:ListTagsForResource",
    ]
    resources = [
      "arn:aws:ivs:${local.region}:${local.account}:recording-configuration/*",
      "arn:aws:ivs:${local.region}:${local.account}:playback-key/*",
    ]
  }
  # IVS escribe en S3 con su rol vinculado, que se crea con la primera configuración de grabación
  statement {
    sid       = "IvsServiceLinkedRole"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:aws:iam::${local.account}:role/aws-service-role/ivs.amazonaws.com/*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["ivs.amazonaws.com"]
    }
  }
  # Con estas credenciales IVS le da a su rol permiso de escribir en el bucket de grabaciones
  statement {
    sid       = "IvsPermisoBucket"
    actions   = ["iam:PutRolePolicy", "iam:AttachRolePolicy", "iam:DeleteRolePolicy"]
    resources = ["arn:aws:iam::${local.account}:role/aws-service-role/ivs.amazonaws.com/AWSServiceRoleForIVSRecordToS3*"]
  }
  # El destroy borra los canales y las salas que creó la Lambda (Terraform no los conoce)
  statement {
    sid       = "IvsListar"
    actions   = ["ivs:ListChannels", "ivschat:ListRooms"]
    resources = ["*"] # List no acepta ARN
  }
  statement {
    sid     = "IvsBorrarCanales"
    actions = ["ivs:DeleteChannel", "ivs:StopStream", "ivschat:DeleteRoom"]
    resources = [
      "arn:aws:ivs:${local.region}:${local.account}:channel/*",
      "arn:aws:ivschat:${local.region}:${local.account}:room/*",
    ]
  }
  statement {
    sid = "ReglaGrabaciones"
    actions = [
      "events:PutRule", "events:DeleteRule", "events:DescribeRule",
      "events:PutTargets", "events:RemoveTargets", "events:ListTargetsByRule",
      "events:TagResource", "events:UntagResource", "events:ListTagsForResource",
    ]
    resources = ["arn:aws:events:${local.region}:${local.account}:rule/${each.value.prefix}-*"]
  }
  statement {
    sid = "LlavesCloudFront"
    actions = [
      "cloudfront:CreatePublicKey", "cloudfront:GetPublicKey", "cloudfront:UpdatePublicKey", "cloudfront:DeletePublicKey",
      "cloudfront:CreateKeyGroup", "cloudfront:GetKeyGroup", "cloudfront:UpdateKeyGroup", "cloudfront:DeleteKeyGroup",
    ]
    resources = ["*"] # las llaves y los grupos de CloudFront no aceptan ARN
  }
}

# Lo que protege el stack: WAF, alarmas y respaldos
data "aws_iam_policy_document" "deploy_proteccion" {
  for_each = local.ambientes
  #checkov:skip=CKV_AWS_356:DescribeAlarms, backup-storage:MountCapsule, tag:GetResources, ssm:DescribeParameters, las consultas guardadas de Logs, route53:ListHostedZones, GetChange y acm:RequestCertificate no aceptan ARN.
  statement {
    sid = "Waf"
    actions = [
      "wafv2:CreateWebACL", "wafv2:GetWebACL", "wafv2:UpdateWebACL", "wafv2:DeleteWebACL",
      "wafv2:ListTagsForResource", "wafv2:TagResource", "wafv2:UntagResource",
    ]
    resources = ["arn:aws:wafv2:${local.region}:${local.account}:global/webacl/${each.value.prefix}-*/*"]
  }
  statement {
    sid = "Alarmas"
    actions = [
      "cloudwatch:PutMetricAlarm", "cloudwatch:DeleteAlarms",
      "cloudwatch:ListTagsForResource", "cloudwatch:TagResource", "cloudwatch:UntagResource",
    ]
    resources = ["arn:aws:cloudwatch:${local.region}:${local.account}:alarm:${each.value.prefix}-*"]
  }
  statement {
    sid       = "AlarmasLeer"
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = ["*"]
  }
  statement {
    sid       = "Dashboard"
    actions   = ["cloudwatch:PutDashboard", "cloudwatch:GetDashboard", "cloudwatch:DeleteDashboards"]
    resources = ["arn:aws:cloudwatch::${local.account}:dashboard/${each.value.prefix}"]
  }
  statement {
    sid       = "ConsultasGuardadas"
    actions   = ["logs:PutQueryDefinition", "logs:DescribeQueryDefinitions", "logs:DeleteQueryDefinition"]
    resources = ["*"] # las consultas guardadas no tienen ARN
  }
  # Dominio propio: registros en la zona de Route 53 de la cuenta y el certificado de CloudFront
  statement {
    sid       = "Dominio"
    actions   = ["route53:GetHostedZone", "route53:ListResourceRecordSets", "route53:ChangeResourceRecordSets", "route53:ListTagsForResource"]
    resources = ["arn:aws:route53:::hostedzone/*"]
  }
  statement {
    sid       = "DominioLeer"
    actions   = ["route53:ListHostedZones", "route53:GetChange", "acm:RequestCertificate", "acm:ListCertificates"]
    resources = ["*"]
  }
  statement {
    sid       = "Certificado"
    actions   = ["acm:DescribeCertificate", "acm:DeleteCertificate", "acm:ListTagsForCertificate", "acm:AddTagsToCertificate", "acm:RemoveTagsFromCertificate"]
    resources = ["arn:aws:acm:${local.region}:${local.account}:certificate/*"]
  }
  # Al final del destroy se listan los recursos con la etiqueta del proyecto (solo lectura)
  statement {
    sid       = "TagsLeer"
    actions   = ["tag:GetResources"]
    resources = ["*"] # la API de etiquetas no acepta ARN
  }
  # Llaves VAPID de Web Push en Parameter Store
  statement {
    sid = "ParametrosVapid"
    actions = [
      "ssm:PutParameter", "ssm:GetParameter", "ssm:GetParameters", "ssm:DeleteParameter",
      "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource", "ssm:ListTagsForResource",
    ]
    resources = ["arn:aws:ssm:${local.region}:${local.account}:parameter/${each.value.prefix}-*"]
  }
  statement {
    sid       = "ParametrosListar"
    actions   = ["ssm:DescribeParameters"]
    resources = ["*"] # DescribeParameters no acepta ARN
  }
  statement {
    sid = "AvisosSns"
    actions = [
      "sns:CreateTopic", "sns:DeleteTopic", "sns:GetTopicAttributes", "sns:SetTopicAttributes",
      "sns:Subscribe", "sns:Unsubscribe", "sns:GetSubscriptionAttributes", "sns:SetSubscriptionAttributes",
      "sns:ListSubscriptionsByTopic", "sns:TagResource", "sns:UntagResource", "sns:ListTagsForResource",
    ]
    resources = ["arn:aws:sns:${local.region}:${local.account}:${each.value.prefix}-*"]
  }
  statement {
    sid = "BackupVault"
    actions = [
      "backup:CreateBackupVault", "backup:DescribeBackupVault", "backup:DeleteBackupVault",
      "backup:ListRecoveryPointsByBackupVault", "backup:DeleteRecoveryPoint",
      "backup:TagResource", "backup:UntagResource", "backup:ListTags",
    ]
    resources = ["arn:aws:backup:${local.region}:${local.account}:backup-vault:${each.value.prefix}-*"]
  }
  # Vaciar el vault en el destroy: cada copia es un recurso aparte (su id es aleatorio).
  # Las de Aurora son snapshots de RDS que AWS Backup nombra "awsbackup:..."
  statement {
    sid     = "BackupRecoveryPoints"
    actions = ["backup:DescribeRecoveryPoint", "backup:DeleteRecoveryPoint"]
    resources = [
      "arn:aws:backup:${local.region}:${local.account}:recovery-point:*",
      "arn:aws:rds:${local.region}:${local.account}:cluster-snapshot:awsbackup:*",
    ]
  }
  statement {
    sid       = "BackupRdsSnapshots"
    actions   = ["rds:DescribeDBClusterSnapshots", "rds:DeleteDBClusterSnapshot"]
    resources = ["arn:aws:rds:${local.region}:${local.account}:cluster-snapshot:awsbackup:*"]
  }
  statement {
    sid = "BackupPlan"
    actions = [
      "backup:CreateBackupPlan", "backup:GetBackupPlan", "backup:UpdateBackupPlan", "backup:DeleteBackupPlan",
      "backup:CreateBackupSelection", "backup:GetBackupSelection", "backup:DeleteBackupSelection",
      "backup:TagResource", "backup:UntagResource", "backup:ListTags",
    ]
    resources = ["arn:aws:backup:${local.region}:${local.account}:backup-plan:*"] # el id del plan es aleatorio
  }
  # Crear un vault exige esto aunque no sea un recurso propio
  statement {
    sid       = "BackupStorage"
    actions   = ["backup-storage:MountCapsule"]
    resources = ["*"]
  }
  statement {
    sid       = "KmsViaBackup"
    actions   = ["kms:DescribeKey", "kms:CreateGrant", "kms:Decrypt", "kms:GenerateDataKey", "kms:RetireGrant"]
    resources = ["arn:aws:kms:${local.region}:${local.account}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["backup.${local.region}.amazonaws.com"]
    }
  }
  statement {
    sid       = "PassBackupRole"
    actions   = ["iam:PassRole"]
    resources = ["arn:aws:iam::${local.account}:role/${each.value.prefix}-backup"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["backup.amazonaws.com"]
    }
  }
}

locals {
  # app: estado, IAM, Lambda, logs, API Gateway, Cognito · datos: Aurora, red, colas, eventos,
  # DynamoDB, S3, CloudFront · proteccion: WAF, alarmas y respaldos
  politicas = merge([
    for a in keys(local.ambientes) : {
      "${a}-app"        = { ambiente = a, pieza = "app", json = data.aws_iam_policy_document.deploy_app[a].json }
      "${a}-datos"      = { ambiente = a, pieza = "datos", json = data.aws_iam_policy_document.deploy_datos[a].json }
      "${a}-proteccion" = { ambiente = a, pieza = "proteccion", json = data.aws_iam_policy_document.deploy_proteccion[a].json }
      "${a}-video"      = { ambiente = a, pieza = "video", json = data.aws_iam_policy_document.deploy_video[a].json }
    }
  ]...)
}

resource "aws_iam_policy" "deploy" {
  for_each    = local.politicas
  name        = "lab09-github-actions-${each.key}"
  description = "Permisos mínimos del pipeline para desplegar el stack de ${each.value.ambiente} de StreamNote (${each.value.pieza})"
  policy      = each.value.json
}

resource "aws_iam_role_policy_attachment" "deploy" {
  for_each   = aws_iam_policy.deploy
  role       = aws_iam_role.github_deploy[local.politicas[each.key].ambiente].name
  policy_arn = each.value.arn
}

# El rol y las políticas de dev ya existían: se mueven a su llave sin volver a crearse
moved {
  from = aws_iam_role.github_deploy
  to   = aws_iam_role.github_deploy["dev"]
}

moved {
  from = aws_iam_policy.deploy["app"]
  to   = aws_iam_policy.deploy["dev-app"]
}

moved {
  from = aws_iam_policy.deploy["datos"]
  to   = aws_iam_policy.deploy["dev-datos"]
}

moved {
  from = aws_iam_policy.deploy["proteccion"]
  to   = aws_iam_policy.deploy["dev-proteccion"]
}

moved {
  from = aws_iam_role_policy_attachment.deploy["app"]
  to   = aws_iam_role_policy_attachment.deploy["dev-app"]
}

moved {
  from = aws_iam_role_policy_attachment.deploy["datos"]
  to   = aws_iam_role_policy_attachment.deploy["dev-datos"]
}

moved {
  from = aws_iam_role_policy_attachment.deploy["proteccion"]
  to   = aws_iam_role_policy_attachment.deploy["dev-proteccion"]
}

# 5) Presupuestos: avisan por correo antes de que el gasto se pase de lo planeado.
#    (Antes estaban hechos a mano en la consola; se importaron una vez y se reemplazaron por estos.)
variable "correos_alertas" {
  description = "Correos del equipo que reciben los avisos. Se pasan con TF_VAR_correos_alertas='[\"a@x.com\",\"b@y.com\"]': no van en el repo"
  type        = list(string)

  validation {
    condition     = length(var.correos_alertas) >= 1 && length(var.correos_alertas) <= 10 # AWS admite hasta 10 por aviso
    error_message = "Pon entre 1 y 10 correos."
  }
}

# 10 USD al mes para toda la cuenta: avisa al 85 % y al 100 % de lo gastado, y si el pronóstico pasa el 100 %
resource "aws_budgets_budget" "mensual" {
  name             = "streamnote-mensual"
  budget_type      = "COST"
  limit_amount     = "10.0"
  limit_unit       = "USD"
  time_unit        = "MONTHLY"
  metrics          = ["UnblendedCost"]
  billing_view_arn = "arn:aws:billing::${local.account}:billingview/primary"
  tags             = { servicio = "costos" }

  # Los créditos y reembolsos no cuentan: el presupuesto mide lo que se consume
  filter_expression {
    not {
      dimensions {
        key    = "RECORD_TYPE"
        values = ["Credit", "Refund"]
      }
    }
  }

  # Lo gastado de verdad pasa el 85 % (hay tiempo de apagar algo) y el 100 %
  dynamic "notification" {
    for_each = [85, 100]
    content {
      notification_type          = "ACTUAL"
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = var.correos_alertas
    }
  }

  # AWS proyecta el gasto del mes y avisa antes de que pase
  notification {
    notification_type          = "FORECASTED"
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    subscriber_email_addresses = var.correos_alertas
  }
}

# 1 USD al día: detecta un día raro (algo encendido de más) sin esperar a fin de mes.
# Un presupuesto diario no admite pronóstico, solo lo gastado.
resource "aws_budgets_budget" "diario" {
  name             = "streamnote-diario"
  budget_type      = "COST"
  limit_amount     = "1.0"
  limit_unit       = "USD"
  time_unit        = "DAILY"
  metrics          = ["UnblendedCost"]
  billing_view_arn = "arn:aws:billing::${local.account}:billingview/primary"
  tags             = { servicio = "costos" }

  filter_expression {
    not {
      dimensions {
        key    = "RECORD_TYPE"
        values = ["Credit", "Refund"]
      }
    }
  }

  dynamic "notification" {
    for_each = [50, 75]
    content {
      notification_type          = "ACTUAL"
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      subscriber_email_addresses = var.correos_alertas
    }
  }
}

# 6) Detección de drift: rol de solo lectura, solo desde el environment drift (rama main)
data "aws_iam_policy_document" "trust_drift" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:EdwBryan@268266098/StreamNote@1435819305:environment:drift"]
    }
  }
}

resource "aws_iam_role" "drift" {
  name               = "lab09-github-actions-drift"
  assume_role_policy = data.aws_iam_policy_document.trust_drift.json
}

resource "aws_iam_role_policy_attachment" "drift_lectura" {
  role       = aws_iam_role.drift.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "drift" {
  statement {
    sid       = "AvisarPorCorreo"
    actions   = ["sns:Publish"]
    resources = [for a in keys(local.ambientes) : "arn:aws:sns:${local.region}:${local.account}:streamnote-${a}-alertas"]
  }
  # ReadOnlyAccess también lee datos; el plan solo necesita la configuración
  statement {
    sid    = "SinDatosDeUsuarios"
    effect = "Deny"
    actions = [
      "dynamodb:GetItem", "dynamodb:BatchGetItem", "dynamodb:Query", "dynamodb:Scan", "dynamodb:PartiQLSelect",
      "sqs:ReceiveMessage", "logs:GetLogEvents", "logs:FilterLogEvents", "logs:StartQuery", "logs:StartLiveTail",
      "cognito-idp:ListUsers", "cognito-idp:ListUsersInGroup", "cognito-idp:AdminGetUser",
      "rds:DownloadDBLogFilePortion", "rds:DownloadCompleteDBLogFile",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "SinArchivosDeUsuarios"
    effect    = "Deny"
    actions   = ["s3:GetObject", "s3:GetObjectVersion"]
    resources = [for a in keys(local.ambientes) : "arn:aws:s3:::streamnote-${a}-*/*"]
  }
}

resource "aws_iam_role_policy" "drift" {
  name   = "avisar-sin-datos"
  role   = aws_iam_role.drift.id
  policy = data.aws_iam_policy_document.drift.json
}

output "role_arns" {
  value = { for a, r in aws_iam_role.github_deploy : a => r.arn }
}

output "drift_role_arn" {
  value = aws_iam_role.drift.arn
}

output "state_bucket" {
  value = local.state_bucket
}
