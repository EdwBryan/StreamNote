# Producción: se despliega desde main, con aprobación, solo para la expo.
stage                 = "prod"
is_prod               = true
db_with_reader        = true # escritor y lector en zonas distintas (RNF-04)
db_min_acu            = 0.5  # sin pausa: guardar en menos de 2 s (RNF-03)
auth_mode             = "cognito"
backup_retention_days = 730 # RNF-02: 2 años
