# Una regla por cada RNF que se fija en el código. plan.yml las corre con prod.tfvars y el PR
# no pasa si alguna falla. Los RNF de comportamiento (latencia, usuarios) se miden en QA.
from checkov.common.models.enums import CheckCategories, CheckResult
from checkov.terraform.checks.module.base_module_check import BaseModuleCheck
from checkov.terraform.checks.resource.base_resource_check import BaseResourceCheck


def valor(conf, *ruta):
    v = conf
    for paso in ruta:
        if isinstance(v, list):
            v = v[0] if v else None
        if not isinstance(v, dict):
            return None
        v = v.get(paso)
    return v[0] if isinstance(v, list) and v else v


def numero(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


class Regla(BaseResourceCheck):
    def __init__(self, rnf, nombre, recursos, prueba):
        self.prueba = prueba
        super().__init__(name=f"{rnf}: {nombre}", id=f"CKV_SN_{len(Regla.ids) + 1:02d}",
                         categories=[CheckCategories.GENERAL_SECURITY], supported_resources=recursos)
        Regla.ids.append(self.id)

    ids = []

    def scan_resource_conf(self, conf):
        r = self.prueba(conf)
        if r is None:
            return CheckResult.UNKNOWN
        return CheckResult.PASSED if r else CheckResult.FAILED


class ReglaModulo(BaseModuleCheck):
    def __init__(self, rnf, nombre, modulo, prueba):
        self.modulo, self.prueba = modulo, prueba
        super().__init__(name=f"{rnf}: {nombre}", id="CKV_SN_00",
                         categories=[CheckCategories.GENERAL_SECURITY])

    def scan_module_conf(self, conf):
        if not str(valor(conf, "source")).endswith(self.modulo):
            return CheckResult.UNKNOWN
        return CheckResult.PASSED if self.prueba(conf) else CheckResult.FAILED


def alarma(sufijo, prueba):
    def f(conf):
        if not str(valor(conf, "alarm_name")).endswith(sufijo):
            return None
        return prueba(numero(valor(conf, "threshold")))
    return f


# reintentos y ventana (s) de cada cola: 3 en 5 min, 3 en 2 min (avisos) y 9 (grabaciones)
COLAS = {"note-writes": (3, 300), "domain-events": (3, 300), "push-deliveries": (3, 120), "media-jobs": (9, None)}


def cola(conf):
    nombre = str(valor(conf, "name"))
    if nombre.endswith("-dlq"):
        return None
    clave = next((k for k in COLAS if nombre.endswith(k)), None)
    redrive = valor(conf, "redrive_policy")
    if clave is None or not isinstance(redrive, dict):
        return False
    reintentos = numero(redrive.get("maxReceiveCount"))
    esperados, ventana = COLAS[clave]
    if reintentos is None or reintentos - 1 != esperados:
        return False
    return ventana is None or esperados * numero(valor(conf, "visibility_timeout_seconds")) <= ventana


def corte(conf):
    if not str(valor(conf, "alarm_name")).endswith("-api-corte"):
        return None
    periodos = [numero(valor(q, "metric", "period")) for q in conf.get("metric_query", []) if valor(q, "metric")]
    return bool(periodos) and (numero(valor(conf, "evaluation_periods")) or 99) * max(periodos) <= 900


reglas = [
    Regla("RNF-01", "alarma si la disponibilidad horaria baja de 99.5 %", ["aws_cloudwatch_metric_alarm"],
          alarma("-api-disponibilidad", lambda t: t is not None and t >= 99.5)),
    Regla("RNF-02", "Aurora se puede recuperar a cualquier segundo de los últimos 35 días", ["aws_rds_cluster"],
          lambda c: (numero(valor(c, "backup_retention_period")) or 0) >= 35),
    Regla("RNF-02", "las tablas de DynamoDB guardan sus cambios (recuperación por segundo)", ["aws_dynamodb_table"],
          lambda c: valor(c, "point_in_time_recovery", "enabled") is True),
    Regla("RNF-03", "Aurora no se pausa en producción", ["aws_rds_cluster"],
          lambda c: (numero(valor(c, "serverlessv2_scaling_configuration", "min_capacity")) or 0) > 0),
    Regla("RNF-04", "Aurora tiene un lector en otra zona en producción", ["aws_rds_cluster_instance"],
          lambda c: "reader" in (valor(c, "for_each") or {})),
    Regla("RNF-05, 10 y 11", "cada cola reintenta las veces y en el tiempo que fija su RNF", ["aws_sqs_queue"], cola),
    Regla("RNF-05 y 11", "lo que sigue fallando se guarda 14 días", ["aws_sqs_queue"],
          lambda c: numero(valor(c, "message_retention_seconds")) == 1209600),
    Regla("RNF-06", "se bloquea la IP que pasa de 3 000 solicitudes en 5 minutos", ["aws_wafv2_web_acl"],
          lambda c: valor(c, "rule", "statement", "rate_based_statement", "aggregate_key_type") == "IP"
          and (numero(valor(c, "rule", "statement", "rate_based_statement", "limit")) or 1e9) <= 3000
          and numero(valor(c, "rule", "statement", "rate_based_statement", "evaluation_window_sec")) == 300),
    Regla("RNF-06", "la API se limita a 500 solicitudes por segundo (1 000 en ráfaga)", ["aws_apigatewayv2_stage"],
          lambda c: None if valor(c, "name") != "$default" else
          (numero(valor(c, "default_route_settings", "throttling_rate_limit")) or 1e9) <= 500
          and (numero(valor(c, "default_route_settings", "throttling_burst_limit")) or 1e9) <= 1000),
    Regla("RNF-08", "cada transmisión se graba directo en el almacenamiento", ["aws_ivs_recording_configuration"],
          lambda c: valor(c, "destination_configuration", "s3", "bucket_name") is not None),
    Regla("RNF-08", "alarma si una grabación tarda más de 15 minutos", ["aws_cloudwatch_metric_alarm"],
          alarma("-grabacion-lenta", lambda t: t is not None and t <= 900)),
    Regla("RNF-10", "cada función tiene un límite de ejecuciones simultáneas", ["aws_lambda_function"],
          lambda c: valor(c, "reserved_concurrent_executions") is not None),
    Regla("RNF-12", "alarma si los errores de la API pasan del 2 %", ["aws_cloudwatch_metric_alarm"],
          alarma("-api-errores", lambda t: t is not None and t <= 2)),
    Regla("RNF-14", "las rutas de la API validan el token de sesión", ["aws_apigatewayv2_route"],
          lambda c: None if str(valor(c, "route_key")).startswith("$") else valor(c, "authorization_type") == "JWT"),
    Regla("RNF-16", "la grabación espera 60 segundos al transmisor", ["aws_ivs_recording_configuration"],
          lambda c: (numero(valor(c, "recording_reconnect_window_seconds")) or 0) >= 60),
    Regla("RNF-18", "alarma si una escritura espera más de 5 minutos", ["aws_cloudwatch_metric_alarm"],
          alarma("-note-writes-atrasadas", lambda t: t is not None and t <= 300)),
    Regla("RNF-01", "alarma si la API está caída 15 minutos seguidos", ["aws_cloudwatch_metric_alarm"], corte),
]

respaldo = ReglaModulo("RNF-02", "cada copia diaria se guarda 2 años en producción", "modules/backup",
                       lambda c: (numero(valor(c, "retention_days")) or 0) >= 730)
