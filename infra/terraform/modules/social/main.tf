# Tabla social (diseño de una sola tabla): comentarios y reacciones de las notas,
# suscripciones de Web Push y conexiones WebSocket abiertas.
#   pk               sk                          qué es
#   note#<id>        comment#<fecha>#<id>        un comentario
#   note#<id>        reaction#<tipo>#<usuario>   una reacción
#   user#<id>        push#<hash del endpoint>    una suscripción de Web Push
#   user#<id>        delivery#<id>               intento de entrega de Web Push
#   channel#<canal>  conn#<id de conexión>       una conexión que escucha ese canal
#   conn#<id>        meta                        la conexión: de quién es y qué canales escucha

variable "prefix" {
  type = string
}

resource "aws_dynamodb_table" "social" {
  #checkov:skip=CKV_AWS_119:Cifrada con la llave de AWS. Una llave propia (CMK) cuesta 1 USD al mes y no cambia quién puede leerla.
  name         = "${var.prefix}-social"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"
  range_key    = "sk"

  attribute {
    name = "pk"
    type = "S"
  }

  attribute {
    name = "sk"
    type = "S"
  }

  # Las conexiones WebSocket se borran solas aunque el navegador se cierre sin avisar.
  ttl {
    attribute_name = "expiresAt"
    enabled        = true
  }

  # Permite volver la tabla a cualquier segundo de los últimos 35 días.
  point_in_time_recovery {
    enabled = true
  }
}

output "table_name" {
  value = aws_dynamodb_table.social.name
}

output "table_arn" {
  value = aws_dynamodb_table.social.arn
}
