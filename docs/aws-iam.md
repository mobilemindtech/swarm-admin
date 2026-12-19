# Credenciais AWS do backend (IAM)

O backend chama as APIs da AWS diretamente (SigV4, sem `aws` CLI) e precisa
de uma identidade IAM com permissão só para o que usa:

| Serviço | Ações | Para quê |
|---|---|---|
| CodeBuild | `ListProjects`, `ListBuildsForProject`, `BatchGetBuilds`, `StartBuild`, `StopBuild`, `BatchDeleteBuilds` | builds dos apps |
| CloudWatch Logs | `GetLogEvents`, `FilterLogEvents`, `DescribeLogStreams` | logs dos builds (websocket) |
| ECR | `GetAuthorizationToken` + leitura de imagens | `docker login` para o `stack deploy --with-registry-auth` (os nós do swarm puxam as imagens com esse token) |
| S3 | `ListBucket`, `GetObject` | relatórios de stats |

## Qual identidade usar

- **Servidor numa EC2**: use uma **role de instância** (instance profile).
  Não há chave para guardar nem rotacionar; o backend obtém credenciais
  temporárias pelo IMDSv2. É a opção recomendada.
- **Servidor fora da AWS**: um **usuário IAM** com access key, passada ao
  backend por `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` (ou por um
  arquivo de credenciais com `AWS_SHARED_CREDENTIALS_FILE` e `AWS_PROFILE`).

Ordem em que o backend procura credenciais: variáveis de ambiente → arquivo
de credenciais → role da instância (IMDSv2).

## Política

Troque `ACCOUNT_ID`, `REGION`, os grupos de logs e os buckets. Os builds
atuais gravam no grupo de logs **`cloudbuild`** (definido nos projetos do
CodeBuild), além do padrão `/aws/codebuild/<projeto>`; inclua todos os grupos
que os projetos usam.

Salve como `swarm-adm-policy.json`:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "CodeBuildList",
      "Effect": "Allow",
      "Action": ["codebuild:ListProjects"],
      "Resource": "*"
    },
    {
      "Sid": "CodeBuildProjects",
      "Effect": "Allow",
      "Action": [
        "codebuild:ListBuildsForProject",
        "codebuild:BatchGetBuilds",
        "codebuild:StartBuild",
        "codebuild:StopBuild",
        "codebuild:BatchDeleteBuilds"
      ],
      "Resource": "arn:aws:codebuild:REGION:ACCOUNT_ID:project/*"
    },
    {
      "Sid": "BuildLogs",
      "Effect": "Allow",
      "Action": [
        "logs:GetLogEvents",
        "logs:FilterLogEvents",
        "logs:DescribeLogStreams"
      ],
      "Resource": [
        "arn:aws:logs:REGION:ACCOUNT_ID:log-group:cloudbuild:*",
        "arn:aws:logs:REGION:ACCOUNT_ID:log-group:/aws/codebuild/*:*"
      ]
    },
    {
      "Sid": "EcrToken",
      "Effect": "Allow",
      "Action": ["ecr:GetAuthorizationToken"],
      "Resource": "*"
    },
    {
      "Sid": "EcrPull",
      "Effect": "Allow",
      "Action": [
        "ecr:BatchCheckLayerAvailability",
        "ecr:GetDownloadUrlForLayer",
        "ecr:BatchGetImage"
      ],
      "Resource": "arn:aws:ecr:REGION:ACCOUNT_ID:repository/*"
    },
    {
      "Sid": "StatsBuckets",
      "Effect": "Allow",
      "Action": ["s3:ListBucket"],
      "Resource": ["arn:aws:s3:::BUCKET_DOS_STATS"]
    },
    {
      "Sid": "StatsObjects",
      "Effect": "Allow",
      "Action": ["s3:GetObject"],
      "Resource": ["arn:aws:s3:::BUCKET_DOS_STATS/*"]
    }
  ]
}
```

Para restringir mais: troque `project/*` pelos ARNs dos projetos e
`repository/*` pelos repositórios usados nas stacks.

## Criar (usuário IAM, fora da AWS)

Com uma conta administradora (uma vez só):

```sh
aws iam create-policy --policy-name swarm-adm \
  --policy-document file://swarm-adm-policy.json

aws iam create-user --user-name swarm-adm
aws iam attach-user-policy --user-name swarm-adm \
  --policy-arn arn:aws:iam::ACCOUNT_ID:policy/swarm-adm

aws iam create-access-key --user-name swarm-adm
```

O último comando mostra `AccessKeyId` e `SecretAccessKey` **uma única vez**.
Guarde no ambiente do serviço (não no repositório), por exemplo num
`EnvironmentFile` do systemd com permissão `600`:

```ini
# /etc/swarm-adm/env  (chmod 600, dono: usuário do serviço)
AWS_ACCESS_KEY_ID=AKIA...
AWS_SECRET_ACCESS_KEY=...
AWS_REGION=us-east-1
```

```ini
# swarm-adm.service
[Service]
EnvironmentFile=/etc/swarm-adm/env
```

Pelo console: IAM → Policies → Create policy (aba JSON, cole a política) →
IAM → Users → Create user `swarm-adm`, sem acesso ao console → Attach
policies directly → `swarm-adm` → na página do usuário, Security credentials
→ Create access key → "Application running outside AWS".

## Criar (role de instância, servidor na EC2)

```sh
cat > trust.json <<'EOF'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {"Service": "ec2.amazonaws.com"},
    "Action": "sts:AssumeRole"
  }]
}
EOF

aws iam create-role --role-name swarm-adm --assume-role-policy-document file://trust.json
aws iam attach-role-policy --role-name swarm-adm \
  --policy-arn arn:aws:iam::ACCOUNT_ID:policy/swarm-adm
aws iam create-instance-profile --instance-profile-name swarm-adm
aws iam add-role-to-instance-profile --instance-profile-name swarm-adm --role-name swarm-adm
aws ec2 associate-iam-instance-profile --instance-id i-XXXXXXXX \
  --iam-instance-profile Name=swarm-adm
```

Nenhuma variável de ambiente é necessária: o backend usa o IMDSv2. Se a
instância exigir IMDSv2 com hop limit 1 e o backend rodar em container,
aumente o hop limit para 2 (`aws ec2 modify-instance-metadata-options
--instance-id i-XXXXXXXX --http-put-response-hop-limit 2`).

## Verificar

```sh
AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=... \
  tclsh9.0 spikes/aws_sigv4.tcl codebuild us-east-1 <projeto>
```

Deve listar os projetos e o último build do projeto. `AccessDeniedException`
indica a ação que falta na política.

## Rotação

Usuário IAM: crie uma segunda chave (`create-access-key`), troque no
`EnvironmentFile`, reinicie o serviço e desative/apague a antiga
(`update-access-key --status Inactive`, `delete-access-key`). Com role de
instância não há rotação manual.
