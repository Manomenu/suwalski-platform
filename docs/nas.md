# NAS: dysk na dane dla k3s

Dane, które nie mają zajmować NVMe serwera (PostgreSQL, później pliki spraw), leżą na
macierzy OpenMediaVault. Droga od fizycznych dysków do wolumenu w Kubernetesie:

```
2 × SSD 2 TB (SATA, kontroler przekazany do VM 113)
  └─ RAID1 (mdadm, /dev/md0), btrfs                          ← OpenMediaVault
       └─ folder współdzielony „proxmox” (podwolumen btrfs, bez CoW)
            └─ eksport NFS /export/proxmox, tylko dla 192.168.0.111
                 └─ magazyn Proxmoksa „nas”                    ← terraform/cluster
                      └─ dysk scsi1 maszyny k3s, 100 GB, cienki ← terraform/cluster
                           └─ ext4 „nas” w /mnt/nas            ← just cluster nas-disk
                                └─ klasa storage „nas”         ← argocd/apps/platform/nas-storage.yaml
                                     └─ wolumeny aplikacji (PostgreSQL)
```

## Co jest w kodzie, a co nie

| Element | Gdzie |
| --- | --- |
| magazyn `nas`, dysk `scsi1`, kolejność startu k3s (`order=2`) | `terraform/cluster` |
| system plików i montowanie w maszynie | `just cluster nas-disk` (`.just/lib/nas-disk.sh`), powtarzalne |
| klasa storage `nas` | Argo: `argocd/apps/platform/nas-storage.yaml` |
| folder `proxmox` i eksport NFS w OMV | **ręcznie**, opis niżej — OMV nie jest zarządzany kodem |
| kolejność startu OMV (`order=1,up=60`) | **ręcznie**: `ssh pve 'qm set 113 --startup order=1,up=60'` — VM 113 nie jest w Terraformie |
| stały adres OMV `192.168.0.197` | **ręcznie** w OMV (Network → ens18 → static), DNS `192.168.0.115` (AdGuard), `1.1.1.1` |

## Ustawienia OMV (zrobione 2.10.2026 przez `omv-rpc`)

- Folder współdzielony `proxmox` na `/dev/md0`, uprawnienia 700.
- `chattr +C` na katalogu folderu: obrazy dysków na btrfs bez copy-on-write, inaczej każdy
  zapis maszyny fragmentuje plik. Pliki tworzone w środku dziedziczą atrybut.
- Stały adres `192.168.0.197/24`, brama `192.168.0.1` (wcześniej DHCP — od tego adresu
  zależą magazyn `nas` i montowanie SMB dla Jellyfina). Router nadal może mieć `.197`
  w puli DHCP: rezerwacja albo wyłączenie tego adresu z puli zapobiega kolizji.
- NFS włączony (wersje 3, 4, 4.1, 4.2). Udział: klient `192.168.0.111/32`, `rw`,
  dodatkowo `sync,no_subtree_check,no_root_squash` — Proxmox zapisuje obrazy jako root.

## Dlaczego tak, a nie NFS w podzie

Postgres dostaje zwykły dysk blokowy z normalną semantyką zapisu; NFS obsługuje Proxmox.
Montowanie NFS wprost w podzie bazy odradza dokumentacja CloudNativePG. SMB (jedyny protokół
włączony wcześniej) nie spełnia wymagań Postgresa w ogóle.

## Uwaga przy zmianach

- **Dysk `scsi1` żyje razem z maszyną k3s.** Odtworzenie maszyny (`destroy`/`replace`
  w planie) usuwa też ten dysk z danymi. Plan pokazuje to w kolumnie „destroy" — to powód,
  żeby się zatrzymać. Kopie poza domem są obowiązkowe przed prawdziwymi danymi.
- **Nowa maszyna:** po `just cluster apply` uruchom `just cluster nas-disk`. Celowo nie ma
  tego w cloud-init: zmiana szablonu cloud-init wymusza postawienie maszyny od nowa.
- **Restart OMV** = przestój aplikacji na NAS-ie (wolumeny czekają, aż NFS wróci).
- Klasa `nas` ma `reclaimPolicy: Retain`: usunięty wolumen zostaje na dysku jako `Released`;
  dane kasuje się świadomie (`kubectl delete pv …` i katalog w `/mnt/nas`).

## Immich: zdjęcia wprost na macierzy

Biblioteka Immich nie stoi na klasie `nas` (dysk 100 GB w maszynie k3s), tylko w folderze
współdzielonym OMV, podpiętym do klastra po NFS (`argocd/manifests/immich/library.yaml`):

```
RAID1 btrfs → udział SMB właściciela → folder „Phone” = folder współdzielony „phone”
  └─ eksport NFS /export/phone (NFSv4: /phone), tylko dla 192.168.0.119, rw,no_root_squash  ← omv-rpc
       └─ PV immich-library → /data w podzie immich-server
```

Oryginały leżą w `Phone/library/<użytkownik>/<rok>/<miesiąc>/` i są widoczne z komputera w
udziale SMB. Węzeł potrzebuje `nfs-common` — instaluje go `just cluster nas-disk`. Baza Immich jest
we wspólnym PostgreSQL (klasa `nas`), bo Postgres nie może stać na udziale sieciowym.

## Kopia poza domem (3-2-1)

NAS to jedna macierz w jednym domu: pożar, kradzież albo błąd zabierają oryginały i kopię naraz.
Dlatego co noc restic wysyła zmiany do Backblaze B2 (`argocd/manifests/offsite-backup/`):

| Co | Gdzie / jak |
| --- | --- |
| Kopiowane | `Phone` (bez miniatur i przekodowanych filmów Immicha), `kariera`, `Pictures`, `Videos`, `random`, `obsidian-vault`, `2fa` (kopia kodów 2FA, zaszyfrowana gpg) |
| Celowo nie | `b2b` (dane klientów), zrzuty PostgreSQL, kopie Proxmoksa |
| Dostęp do NAS | eksport NFS `/export/home` (NFSv4: `/home`), tylko dla 192.168.0.119, **ro**, no_root_squash ← omv-rpc |
| Cel | bucket `suwalski-nas-offsite-c3eaa9`, EU Central, prywatny, „Keep only the last version” |
| Szyfrowanie | restic szyfruje przed wysłaniem; hasło `RESTIC_PASSWORD` w `.secrets/platform.env` i w Bitwardenie |
| Historia | 7 dziennych, 4 tygodniowe, 12 miesięcznych |
| Pewność | 3. dnia miesiąca: odczyt 10% danych z B2 i odtworzenie jednego zdjęcia porównane z NAS-em |
| Alarm | Gatus („kopia poza domem”, „odtworzenie kopii”): błąd albo brak raportu → Discord |
| Koszty | limity w B2 (Caps & Alerts): 0,05 $/dzień za przechowywanie, 0,10 $/dzień za pobieranie, mail przy 75% i 100% |

**Co jest w kodzie, a co nie:** bucket, klucz tylko do niego, limity i filtr maili („Homelab”) są
wyklikane w panelu Backblaze i Gmaila; eksport NFS — przez omv-rpc. Reszta jest w gicie.

**Odtworzenie bez klastra:** na dowolnym komputerze z resticiem ustaw `RESTIC_REPOSITORY`
(z `cronjobs.yaml`), `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` (klucz B2) i `RESTIC_PASSWORD`,
potem `restic snapshots` i `restic restore latest --target <katalog>`.
