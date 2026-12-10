# QA: se despliega con cada merge a qa. Igual a prod (lector en la otra zona), pero Aurora
# se pausa sin uso y se puede destruir: es donde se valida antes de pasar a main.
stage                 = "qa"
is_prod               = false
db_with_reader        = true # escritor y lector en zonas distintas, como prod (RNF-04)
auth_mode             = "cognito"
backup_retention_days = 35
