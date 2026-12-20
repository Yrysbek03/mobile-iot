// СГЕНЕРИРОВАНО scripts/gen_lab11_certs.sh — не править руками.
// SPKI-пины API (sha256 от SubjectPublicKeyInfo, base64).

/// Основной — ключ, который сейчас стоит на сервере; запасной — уже выпущенный,
/// но ещё не развёрнутый. При ротации сервер переходит на запасной ключ, и
/// старые версии приложения продолжают работать (типичная ошибка №7).
const apiPins = <String>{
  'bdDAr2AjVIK/l6DeZ2iv/vz3g/rMgMCJJ1l442Vnuec=', // primary: certs/api/server.key
  'uno2H3ZNDd3NQE1Q4f3d2syuhwQue6xCE9twaebcnOk=', // backup:  certs/api/backup.key (офлайн)
};

/// CA стенда — единственный доверенный корень для API (публичный сертификат).
const apiCaPem = '''
-----BEGIN CERTIFICATE-----
MIIEIjCCAoqgAwIBAgIUBetELBQ55ngDOBRbTEIM/c9WhBwwDQYJKoZIhvcNAQEL
BQAwKTERMA8GA1UECgwITUlvVCBMYWIxFDASBgNVBAMMC01Jb1QgTGFiIENBMB4X
DTI2MTExNDIxNDI0NloXDTI5MDIxNjIxNDI0NlowKTERMA8GA1UECgwITUlvVCBM
YWIxFDASBgNVBAMMC01Jb1QgTGFiIENBMIIBojANBgkqhkiG9w0BAQEFAAOCAY8A
MIIBigKCAYEAxTpFF40D2//V9htOZKYOtIL4Q8OvRMCCWDTaLwsP1F/SbJy/o8l7
1mND0N1MLgueXkBcKAuiJJu9hmGAJGXA59qY1cW2SSMY3nTTblTXbcrdObPwi8RI
EpbemvYw3iVMiQ7VMHz137+uf5d3WDTMl1BvH8ZkMTvZIs+DJ4phDdoHaBO1+EhX
dAfoKPmxvjvG/aObw9fvKMPMcygxadYp3hcGRRwMQnwL81//DjE3ri/bo59BHQMa
YxtV7b7s0DSytMHQCC2c73KsuF2yV3C3uUoz5MI/6j90Sf1VvQ21Nbk3QAZ36tMm
aNL2N31n5mkemWfd7tTm63eoclIfneG7oATW8ORU8VxfbftD0g/5aXjMx3aPDOFe
WviBSllCyKNEjoYMpa6vtGjq+dTcMtSGIMHKt8KPfxjjqWUrgx1XpH2xp52nuij6
SG/JyFoy5+VeLO3PvTvZeg/4GF5kFvZmvZWkdGZnSzjK+BGIYHB1ASIBLqSwdYUv
ZINqrbZ26ohtAgMBAAGjQjBAMB0GA1UdDgQWBBROL+VRdLG8pEqxdT9rtbWgQeky
HTAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjANBgkqhkiG9w0BAQsF
AAOCAYEAvd8yfwUQgPaaMqoClFnZCziLrC2YPE1wxIn+y2PPlo6ec9neH1P3S/76
ZPVW67dVnJfXD1OtBJS+Eku7P+ZYLv+SckJsGrhKJFjToe6xPk+KQR/QgDvU60+U
ZAgrqIx6moHQoWHYs5IVtwrt5wP24Y5UFKKJymlAMmnbayeRpSIQ824Mo5JkoFA8
vISdLy2Lm9xEmHndqWB+TKMcvBSis7qDH/fT/dqHYCBeIkBLo6DWtIhm3iFPgly+
MBQvIDR26DiNDq0fxUK2IzKwRtr2kHBAslqx/zDh9OXUYwGT2+hINeq9bAtff6tB
+fFgWbeA6WBnczThads6DXHRmK54vRoUfvWBu+WVmvThSLpZ1qnQEWLmB7I0RN46
mXSg1UBjNWQPCWwh4EnYUk1jJrIqcrsQBQs4T84AmNI/QyX7nrLKjicB4UhmySES
hKfpfQvYDgCaH8a/lMRzza/zdpKxNk2oKmLFx7ALN+W2x4TBgA/Ri8xeVcopCc7A
0W6axfKA
-----END CERTIFICATE-----
''';
