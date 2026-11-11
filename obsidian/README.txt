Put Obsidian's Local REST API certificate here as: obsidian-local-rest-api.crt
Get it either way:
  - Obsidian > Settings > Local REST API > download/copy the certificate, or
  - PowerShell:  curl.exe -k https://127.0.0.1:27124/obsidian-local-rest-api.crt -o certs/obsidian-local-rest-api.crt
Check it covers 127.0.0.1:
  openssl x509 -in certs/obsidian-local-rest-api.crt -noout -ext subjectAltName
