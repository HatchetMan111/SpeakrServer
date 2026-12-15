# 🎙️ Speakr-Proxmox

One-Click-Installer für [Speakr](https://github.com/murtaza-nasir/speakr) (selbstgehostete Transkription & Notizen aus Audio-Aufnahmen) als unprivilegierter LXC-Container auf Proxmox VE — mit **HTTPS** (nginx + selbstsigniertes Zertifikat), damit auch die Mikrofon-Aufnahme im Browser funktioniert.

Repo: [HatchetMan111/SpeakrServer](https://github.com/HatchetMan111/SpeakrServer) · Installer v1.0.3 · Image-Pin `learnedmachine/speakr:0.12.2-lite`

## Installation

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SpeakrServer/main/install/speakr.sh)"
```

Der Installer gibt am Ende **URL, Admin-Benutzer, Login-E-Mail und Admin-Passwort** aus (Passwort wird generiert und zusätzlich im Container unter `/root/speakr-admin-pass.txt` gespeichert). **Achtung:** Das Login-Formular erwartet die **E-Mail** (`admin@example.com`), nicht den Benutzernamen `admin`.

> ⚠️ Das TLS-Zertifikat ist selbstsigniert (SAN = CT-IP). Der Browser zeigt einmal eine Warnung — akzeptieren, dann läuft auch die Aufnahme über das Mikrofon (Secure Context). Über reines `http://` blockiert der Browser die Aufnahme.

## Provider konfigurieren (wichtig!)

Speakr selbst ist nur die Oberfläche: Transkription und Text-Verarbeitung laufen über austauschbare Provider. **Wichtig:** Ohne Transkriptions-Konfiguration beendet sich Speakr beim Start selbst (Crash-Loop) — der Installer setzt deshalb automatisch einen **Platzhalter-Key** (`sk-kein-api-key-gesetzt`), damit die App startet; echte Transkription läuft erst mit eigenem Key oder ASR-Dienst (Summary und `--status` warnen, solange nur der Platzhalter steht). Die Keys kann der Installer direkt in die `.env` schreiben:

```bash
# Transkription über OpenAI (mit Sprecher-Erkennung/Diarisierung):
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/SpeakrServer/main/install/speakr.sh)" --update --transcription-key sk-...

# Transkription über einen lokalen WhisperX/ASR-Dienst:
... " --update --asr-url http://HOST:9000

# Zusammenfassung/Chat über lokales Ollama (ohne Key):
... " --update --text-base-url http://HOST:11434/v1 --text-model llama3.1

# Zusammenfassung/Chat über OpenRouter/OpenAI-Key:
... " --update --text-key KEY --text-model openai/gpt-4o-mini
```

> Datenschutz-Hinweis: Mit Cloud-Transkription (OpenAI & Co.) verlassen die Audio-Dateien das Haus. Für komplett lokale Verarbeitung einen lokalen ASR-Dienst (`--asr-url`) plus lokales Text-LLM (`--text-base-url`) verwenden.

## Optionen

| Option | Default | Beschreibung |
|---|---|---|
| `--id ID` | nächste freie ab 200 | Container-ID |
| `--hostname NAME` | `speakr` | Container-Hostname |
| `--storage NAME` | `local-lvm` | Storage fürs Rootfs |
| `--rootfs GB` | `20` | Disk-Größe (Audio-Uploads wachsen) |
| `--cores` / `--memory` / `--swap` | `2` / `2048` / `1024` | Ressourcen |
| `--ip CIDR` / `--gateway GW` | DHCP | Statische IP statt DHCP |
| `--port PORT` | `8899` | Öffentlicher HTTPS-Port |
| `--image IMG` | `learnedmachine/speakr:0.12.2-lite` | Image überschreiben (ohne `-lite` = Voll-Image ~4,4 GB für lokale Embeddings) |
| `--version V` | `0.12.2` | Version-Pin |
| `--admin-user` / `--admin-email` | `admin` / `admin@example.com` | Site-Admin |
| `--transcription-key KEY` | – | OpenAI-Transkription |
| `--transcription-model M` | `gpt-4o-transcribe-diarize` | Transkriptions-Modell |
| `--asr-url URL` | – | Lokaler ASR-Dienst (WhisperX) |
| `--text-key KEY` | – | Text-LLM-Key |
| `--text-base-url U` | `https://openrouter.ai/api/v1` | OpenAI-kompatible Text-API |
| `--text-model M` | – | Text-Modellname |
| `--embedding-url U` / `--embedding-key K` | – | Externe Embedding-API für semantische Suche |
| `--force` | – | Vorhandenen Container löschen + neu anlegen |
| `--yes` | – | Rückfragen überspringen |

## Verwaltung

```bash
... " --status     # Status, Provider, TLS, Web-UI
... " --update     # Image aktualisieren (.env + Daten bleiben)
... " --uninstall  # Container löschen (ALLE Daten gehen verloren!)
... " --debug      # volles bash -x-Trace
```

## Architektur im Container

- **Docker CE** + offizielles **Lite-Image** (`learnedmachine/speakr:0.12.2-lite`, ~725 MB ohne PyTorch; alle Funktionen außer lokaler semantischer Suche ohne Embedding-Provider).
- Die App lauscht **nur auf Loopback** (`127.0.0.1:18899`); **nginx terminiert TLS** auf dem öffentlichen Port (Default 8899) mit selbstsigniertem Zertifikat (SAN = CT-IP, wird bei IP-Wechsel per `--update` erneuert) und leitet HTTP → HTTPS um.
- Daten: `/opt/speakr/uploads` (Audio) + `/opt/speakr/instance` (SQLite-DB) als Bind-Mounts; Secrets in `/opt/speakr/.env` (chmod 600).
- systemd-Unit `speakr` (detached oneshot) startet den Stack beim Boot; Container tragen `restart: unless-stopped`.

## Entwicklung

```bash
bash harness/run.sh   # Mock-Harness (214 Assertions, pct/docker/nginx gemockt, Inner läuft echt)
shellcheck install/speakr.sh harness/run.sh
```

## Lizenz

Installer-Script: MIT (siehe [LICENSE](LICENSE)). Speakr selbst ist AGPL-3.0 (Upstream: https://github.com/murtaza-nasir/speakr).
