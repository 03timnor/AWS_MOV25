# Nordvik Fastigheter AB – hyresgästportal på AWS

WordPress-baserad hyresgästportal, provisionerad med CloudFormation i **eu-north-1 (Stockholm)**.
All kod, alla kommentarer, resursnamn och roller är på engelska. Dokumentationen är på svenska.

> **Status:** praktisk del (Del B) är byggd. Ritningar läggs i `pictures/` och Del A skrivs i den här README:n eller i `docs/`.
>
> Repo: [03timnor/AWS_MOV25](https://github.com/03timnor/AWS_MOV25/tree/main/V49_Examination). Alla kommandon nedan körs från mappen `V49_Examination/`.

---

## Arkitektur (underlag för ritning)

```mermaid
flowchart TB
    user([Hyresgäster]) -->|HTTP/HTTPS| waf[AWS WAF valfri]
    waf --> alb
    office([Nordvik kontorsnät<br/>198.51.100.0/24]) -->|/wp-admin| alb

    subgraph vpc[nordvik-vpc 10.0.0.0/16 - eu-north-1]
      subgraph pub[Publika subnät a/b]
        alb[nordvik-alb]
        nat[nordvik-nat<br/>NAT-instans]
      end
      subgraph app[Privata app-subnät a/b]
        asg[nordvik-web-asg<br/>2-6 x t3.micro<br/>Amazon Linux 2023 + WordPress]
      end
      subgraph data[Privata data-subnät a/b - ingen internetväg]
        rds[(nordvik-db<br/>RDS MariaDB Multi-AZ)]
        efs[(nordvik-efs<br/>wp-content)]
      end
    end

    alb --> asg
    asg --> rds
    asg --> efs
    asg -->|utgående uppdateringar| nat
    asg -->|S3 gateway endpoint| s3[(nordvik-backup-03timnor-01<br/>30 dagar)]
    asg -.->|metrics + loggar| cw[CloudWatch<br/>larm + dashboard]
    lambda1[Lambda: portal-healthcheck] -.->|var 5:e min| alb
    lambda2[Lambda: backup-check] -.->|varje timme| s3
    cw --> sns[SNS nordvik-ops-alerts] --> mail([Driftmejl])
```

**Defense in depth – lager för lager**

| Lager | Skydd |
|---|---|
| Kant | ALB tar bara emot 80/443. `/wp-admin`, `/wp-login.php`, `/xmlrpc.php` → 403 utanför `ADMIN_CIDR`. Känsliga filer → 404. Valfri WAF (OWASP, WordPress-regler, rate limit). |
| Nätverk | Tre subnätnivåer i två AZ. Data-subnäten saknar route till internet. NACL per nivå (data tar bara emot 3306/2049 från app-subnäten). VPC Flow Logs (REJECT). |
| Security groups | Kedja: internet → `alb-sg` → `web-sg` → `db-sg` / `efs-sg`. Ingen SSH någonstans. DB och EFS har ingen utgående trafik. |
| Server | Privat IP, IMDSv2 krävs, krypterad EBS, Session Manager i stället för SSH, PHP körs aldrig från uploads, veckovis patchning (SSM). |
| Identitet | Least privilege-roller, inga nycklar på servrarna, MFA + kontorsnät för IT-drift, konsult utan dataåtkomst. |
| Data | RDS krypterad + TLS krävs (`require_secure_transport`), EFS krypterad + TLS + IAM-auktorisering, S3 privat + versionering + servrarna kan inte radera. |
| Spårbarhet | CloudTrail (med loggvalidering), centraliserade loggar, larm om wp-admin exponeras. |

---

## Repo-struktur

```
AWS_MOV25/
  .github/workflows/
    V49_validate.yml        lint av mallar och skript vid push (bara när V49_Examination ändras)
    V49_deploy.yml          (valfri) driftsättning via GitHub Actions + OIDC
    V49_destroy.yml         (valfri) river hela miljön från GitHub
    V49_verify.yml          (valfri) verifierar kraven mot den driftsatta miljön
V49_Examination/
  infra/                      CloudFormation (driftsätts i denna ordning)
    V49_00-foundation.yaml        SNS-larmämne, CloudTrail
    V49_01-network.yaml           VPC, 6 subnät, routetabeller, NACL, NAT, S3-endpoint, Flow Logs
    V49_02-security.yaml          Security groups (kedjade)
    V49_03-data.yaml              RDS MariaDB, EFS, S3-backup, Secrets Manager
    V49_04-iam.yaml               IAM-roller, grupper och bucket policy
    V49_05-app.yaml               ALB, launch template (bootstrap), Auto Scaling, WAF, patchning
    V49_06-monitoring.yaml        Larm, dashboard, två Lambda-kontroller
    V49_07-github-oidc.yaml       (valfri) GitHub Actions-roll utan lagrade nycklar
    V49_08-budget.yaml            Budget 120 USD med larm (us-east-1, se nedan)
  scripts/
    V49_deploy.sh                 Driftsätter alla/valda stackar
    V49_destroy.sh                River allt (stoppar kostnader)
    V49_validate.sh               cfn-lint, validate-template, shellcheck
    V49_verify.sh                 Verifierar kraven och skriver docs/verification-<datum>.md
    V49_set-admin-cidr.sh         Byter administrativt nät (egen IP → kontorsnät)
    V49_create-iam-users.sh       Skapar IT-drift- och konsultanvändare
    V49_load-test.sh              Simulerar månadsskiftet (120 samtidiga)
    V49_alarm-test.sh             Triggar CPU-/minnes-/disklarm
    V49_az-failure-test.sh        Simulerar att en hel AZ faller bort
    V49_backup-now.sh             Kör och verifierar backup direkt
  config/nordvik.env.example  Inställningar (kopieras till config/nordvik.env)
  docs/                       Verifieringsrapporter (skapas av V49_verify.sh)
  pictures/                   Ritningar och skärmdumpar
```

---

## Krav → lösning

| Delmoment | Lösning | Fil |
|---|---|---|
| 1 Compute | Launch template + bootstrap: WordPress-kärna lokalt, `wp-content` på EFS, wp-config och salts genereras, hemligheter hämtas via rollen. Varje ny server byggs identiskt. CloudFormation väntar på `cfn-signal` från varje server. | `V49_05-app.yaml` |
| 2 IAM | 3 användargrupper/roller för människor + 5 tjänsteroller, alla least privilege (se tabell nedan). | `V49_04-iam.yaml` m.fl. |
| 3 Nätverk | VPC i 2 AZ, publikt/app/data, NACL + SG-kedja, admin begränsat till `ADMIN_CIDR`. | `01`, `02`, `05` |
| 4 Storage/DB | RDS MariaDB (hanterad, Multi-AZ), EFS för filer, S3-backup 30 dagar. | `V49_03-data.yaml` |
| 5 IaC | All infrastruktur i parametriserade CloudFormation-mallar, exports/imports mellan stackar, återskapas med `scripts/V49_deploy.sh`. | `infra/` |
| 6 Skalbarhet | ALB + Auto Scaling 2–6 servrar i 2 AZ, CPU target tracking 60 %, schemalagd förvärmning 25:e–2:a. | `V49_05-app.yaml` |
| 7 Monitorering | CloudWatch-agent (minne, disk, loggar), larm CPU > 70 % 5 min, minne > 80 %, disk > 80 % → SNS → driftmejl. Dashboard. | `05`, `06` |
| 8 Cloud native | Serverless hälsokontroller (Lambda), hanterade tjänster, immutable servrar. Strategier dokumenteras i Del A. | `06` |

**VG-täckning**

| VG-kriterium | Hur |
|---|---|
| IAM i komplex lösning med flera roller | `it-ops-admin` (MFA + IP + skydd mot egen eskalering + region-spärr), `consultant-readonly` (explicit deny på data, stöd för cross-account med External ID), `web-role` (deny delete + bucket policy som andra lås), `nat-role`, `flowlogs-role`, `healthcheck-lambda-role`, `backupcheck-lambda-role`, `github-deploy-role` (OIDC). Verifieras med `iam simulate-principal-policy` i `V49_verify.sh`. |
| Huvudsakligen IaC, parametriserat, återskapbart | Allt i 8 mallar. Ingen manuell konsolkonfiguration krävs. `V49_destroy.sh` + `V49_deploy.sh` återskapar miljön. |
| Defense in depth i väsentliga delar | Se tabellen ovan – kant, nät, SG, server, identitet, data, spårbarhet. |
| Automatisera en väsentlig del | Bootstrap av servrar, rolling update med cfn-signal, autoskalning + schemaläggning, nattlig backup (lås på EFS så bara en server kör), självläkande NAT, veckopatchning, Lambda-kontroller, CI-lint och OIDC-deploy, automatiserad verifiering. |

### IAM-matris

| Roll | Vem/vad | Får | Får inte |
|---|---|---|---|
| `nordvik-it-ops-admin` | IT-drift (3 pers, grupp `nordvik-it-ops`) | Driva hela miljön (PowerUser + projektets IAM) | Utan MFA/utanför kontorsnätet, utanför eu-north-1, stoppa CloudTrail, ändra sin egen roll |
| `nordvik-consultant-readonly` | Extern konsult (grupp `nordvik-consultants`) | Se instanser, larm, loggar, dashboard | Läsa S3-data, hemligheter, starta sessioner, ändra något |
| `nordvik-web-role` | Webbservrarna | Läsa sina hemligheter, montera EFS, skriva/läsa backup, skicka loggar/metrics | Radera backup (deny i roll + bucket policy) |
| `nordvik-nat-role` | NAT-instansen | Session Manager | Allt annat |
| `nordvik-flowlogs-role` | VPC Flow Logs | Skriva till sin logggrupp | Allt annat |
| `nordvik-healthcheck-lambda-role` | Lambda | Publicera metrics i `Nordvik/Portal`, egna loggar | Allt annat |
| `nordvik-backupcheck-lambda-role` | Lambda | Lista backup-bucketen (inte läsa innehåll) | Allt annat |
| `nordvik-github-deploy-role` | GitHub Actions (OIDC) | Driftsätta stackarna från `main`/`production` | Ändra sin egen trust, andra regioner |

---

## Driftsättning

**Förutsättningar:** AWS CLI v2 med inloggning i ditt konto, bash, `curl`. (Valfritt: `cfn-lint`, `shellcheck`.)

```bash
cd V49_Examination
cp config/nordvik.env.example config/nordvik.env
# ändra ALERT_EMAIL till din e-post (ADMIN_CIDR lämnas tomt = din egen IP)
scripts/V49_validate.sh            # statisk kontroll
scripts/V49_deploy.sh              # ca 30-40 min första gången (RDS Multi-AZ tar längst tid)
```

Bekräfta prenumerationen i mejlet från AWS SNS. Kör sedan:

```bash
scripts/V49_verify.sh              # PASS/FAIL per krav + rapport i docs/
scripts/V49_create-iam-users.sh it-ops anna.lind erik.berg sara.nyberg
scripts/V49_create-iam-users.sh consultant konsult.extern
```

WordPress-administratörens lösenord ligger i Secrets Manager (hemlighet med taggen `Name=nordvik-wp-admin-secret`):

```bash
aws secretsmanager get-secret-value --secret-id "$(aws cloudformation describe-stacks --stack-name nordvik-data \
  --query "Stacks[0].Outputs[?OutputKey=='WpAdminSecretArn'].OutputValue" --output text)" --query SecretString --output text
```

### Administrativ åtkomst: egen IP → kontorsnät

Under arbetet används din egen publika IP (`/32`), som hittas automatiskt. Regeln styr tre ställen: ALB-reglerna för `/wp-admin` och `/wp-login.php`, trust policyn för IT-driftrollen och spärren för Session Manager/Run Command.

```bash
scripts/V49_set-admin-cidr.sh                    # lab: uppdatera till din nuvarande IP
scripts/V49_set-admin-cidr.sh 198.51.100.0/24    # vid driftsättning: Nordviks kontorsnät
```

Larmet `nordvik-admin-exposed` går om `/wp-admin` någon gång blir nåbart utifrån.

### Tester för dokumentationen

```bash
scripts/V49_load-test.sh 120 15        # månadsskiftet – se servrarna skala ut
scripts/V49_alarm-test.sh cpu          # även: memory | disk | status
scripts/V49_az-failure-test.sh --with-db-failover
scripts/V49_backup-now.sh
```

### Riva miljön

```bash
scripts/V49_destroy.sh                     # tar bort allt inklusive buckets. RDS lämnar en slutlig snapshot.
scripts/V49_destroy.sh --delete-snapshots  # raderar även snapshoten
```

IAM-användarna som skapats med `V49_create-iam-users.sh` plockas ur grupperna men finns kvar. Radera dem i IAM-konsolen om de inte behövs.

### GitHub Actions

Workflows ligger i repots rot (`AWS_MOV25/.github/workflows/`), eftersom GitHub bara läser dem därifrån. De körs bara när något i `V49_Examination/` ändras, så de andra veckorna påverkas inte.

- **`V49_validate.yml`** kör `cfn-lint` och `shellcheck` vid varje push. Den behöver ingen uppsättning.
- **`V49_deploy.yml`** (valfri) driftsätter via OIDC utan lagrade nycklar:
  1. `scripts/V49_deploy.sh github` skapar `nordvik-github-deploy-role`, som bara litar på `repo:03timnor/AWS_MOV25` från `main`/`production`.
  2. GitHub → Settings → Environments → skapa `production` (gärna med dig själv som required reviewer).
  3. GitHub → Settings → Secrets and variables → Actions → Variables: `AWS_DEPLOY_ROLE_ARN`, `ALERT_EMAIL`, `ADMIN_CIDR`, och eventuellt `ENABLE_WEEKLY_REFRESH=true` för att slå på veckokörningen på måndagar.
- **`V49_verify.yml`** (valfri) kör `V49_verify.sh` mot den driftsatta miljön: nätverk, IAM, lagring, skalning, monitorering och kostnad. Den startas manuellt, eller varje dag kl. 07.30 om du sätter variabeln `ENABLE_DAILY_VERIFY=true`. Rapporten visas på körningens sammanfattningssida och sparas som artefakt i 30 dagar. Konto-ID:t maskeras eftersom repot är publikt. Ett misslyckat test gör körningen röd, och då mejlar GitHub dig.
- **`V49_destroy.yml`** (valfri) river hela miljön. Den startas manuellt under Actions → V49 destroy → Run workflow, och du måste skriva `nordvik` i bekräftelsefältet. Du kan också välja att radera den slutliga RDS-snapshoten. GitHub-rollen (stack 07) behålls så att miljön kan driftsättas igen. Den tar du bort lokalt med `scripts/V49_destroy.sh`.

---

## Kapacitet och kostnad

**Kapacitet:** en t3.micro klarar cirka 30 samtidiga besökare under 70 % CPU. Normalt är det 10–20 samtidiga, så 2 servrar räcker (en per AZ). Vid månadsskiftet kommer 120 samtidiga, vilket kräver minst 4 servrar. Därför förvärms gruppen till 4 servrar från den 25:e kl. 06 till den 2:a kl. 23. Target tracking på 60 % CPU lägger till upp till 6 servrar, så att det finns marginal om en AZ faller bort mitt i toppen.

**Kostnad (ungefärlig, eu-north-1, utan free tier – kontrollera i [AWS Pricing Calculator](https://calculator.aws/)):**

| Post | ca USD/mån |
|---|---|
| 2 × t3.micro (+ förvärmning vid månadsskiftet) | 16 + 4 |
| Application Load Balancer + LCU | 20 |
| Publika IPv4-adresser (ALB ×2, NAT ×1) | 11 |
| NAT-instans t4g.micro | 6 |
| RDS db.t4g.micro Multi-AZ + 2 × 20 GB gp3 | 30 |
| EFS ca 20 GB (IA efter 30 dagar) | 4–7 |
| S3-backup, Secrets Manager, CloudWatch, Lambda | 5–8 |
| **Summa** | **ca 95–105** (under 120) |

Kostnadsval: NAT-instans i stället för NAT Gateway (ca 30 USD/mån billigare), S3 gateway endpoint (gratis), Flow Logs bara för REJECT, inkrementell filbackup (`s3 sync` + versionering) i stället för en full kopia på 20 GB per dag, EFS IA och WAF avstängt som standard.

**Free tier / labbläge:** sätt `DB_MULTI_AZ=false` i `config/nordvik.env`. Då ingår databasen i free tier (single-AZ db.t4g.micro). EC2 t3.micro och ALB ingår upp till 750 timmar per månad totalt, och två servrar dygnet runt är ca 1 460 timmar. Konton som skapats efter juli 2025 har i stället ett kreditbaserat free tier. Kör `scripts/V49_destroy.sh` när du inte arbetar.

---

## Tekniska val och avgränsningar

- **AWS Free plan:** kontot tillåter bara Free Tier-instanstyper (därför `t4g.micro` för NAT) och max 1 dags automatiska RDS-backuper (`DB_BACKUP_RETENTION_DAYS=1`). Kravet på 30 dagars backup uppfylls av de nattliga dumparna i S3. Om databasen inte kan köras i Multi-AZ på kontot sätts `DB_MULTI_AZ=false`.
- **Budgeten ligger i us-east-1:** AWS Budgets är en global tjänst för hela kontot, och CloudFormation-resursen `AWS::Budgets::Budget` finns bara i us-east-1. Stacken `nordvik-budget` innehåller ingen data från Nordvik, bara en kostnadsgräns och e-postlarm, så kravet att all data ska ligga i Sverige uppfylls. Regionspärrarna i IT-drift- och GitHub-rollerna har ett undantag för just den stacken.
- **MariaDB 11.4 i stället för MySQL:** MySQL 8.0 har gått över till RDS Extended Support (extra kostnad), och MySQL 8.4 använder `caching_sha2_password`, som klientverktygen i Amazon Linux 2023 har problem med. MariaDB 11.4 är en LTS-version och fullt kompatibel med WordPress.
- **NAT-instans (en AZ):** om AZ:n med NAT-instansen faller fortsätter portalen att svara (inkommande trafik går via ALB), men servrarna tappar utgående trafik (patchar, metrics). Byt till `NAT_TYPE=Gateway` för högre tillgänglighet till högre kostnad.
- **HTTP i labbet:** HTTPS kräver en egen domän och ett ACM-certifikat (`CERTIFICATE_ARN`, `DOMAIN_NAME`). Mallen hanterar då HTTPS, omdirigering från HTTP och TLS 1.3-policy.
- **`/wp-login.php` spärras utanför kontorsnätet.** Portalen är tänkt för publika sidor. Om hyresgäster ska logga in i WordPress behöver regeln justeras.
- **WordPress använder databasens masteranvändare.** Nästa steg vore en separat applikationsanvändare med rättigheter bara på `wordpress`-databasen.
- **IT-driftrollen** kan skapa nya `nordvik-*`-roller. En permission boundary skulle stänga den vägen helt.
