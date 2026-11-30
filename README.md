# Installeur supervision : Zabbix · Grafana · Wazuh

Un seul fichier, `install.sh`, qui installe et configure Zabbix, Grafana ou Wazuh sur un serveur Linux.
Il pose quelques questions, fait tout le reste, puis affiche l'adresse, l'identifiant et le mot de passe
pour se connecter.

## Avant de commencer

Le serveur doit avoir :

- son **nom** et son **IP fixe** déjà configurés ;
- un **accès à Internet** (le programme télécharge les paquets officiels) ;
- une de ces distributions : Debian, Ubuntu, Rocky Linux, AlmaLinux (voir le tableau plus bas).

## Lancer depuis la clé USB

1. Formatez la clé en **FAT32** et copiez-y `install.sh`.
2. Branchez la clé sur le serveur, puis :

```bash
lsblk                              # repérer la clé, souvent sdb (sdb1)
sudo mkdir -p /mnt/usb
sudo mount /dev/sdb1 /mnt/usb
cd /mnt/usb
sudo bash install.sh
```

3. À la fin, avant de retirer la clé :

```bash
cd /
sudo umount /mnt/usb
```

> Serveur virtuel (VMware, Proxmox, VirtualBox) : attachez d'abord la clé à la machine virtuelle
> dans l'hyperviseur, sinon `lsblk` ne la verra pas.

## Lancer par téléchargement

Sur un serveur qui a Internet, sans clé :

```bash
curl -fsSL https://raw.githubusercontent.com/Lampadaaaa-art/installeur-supervision/main/install.sh -o install.sh && sudo bash install.sh
```

> Cette commande ne marche que si le dépôt GitHub est **public**.

## Ce que fait le programme

| Choix | Questions posées | Ce qui est installé et réglé |
|---|---|---|
| **Zabbix** | nom de la base, utilisateur, mot de passe de la base, mot de passe du compte `Admin` | dépôt officiel, serveur Zabbix, interface web (Apache), agent, MariaDB, base et schéma, configuration sans assistant, mot de passe `Admin`, pare-feu, SELinux (Rocky/Alma) |
| **Grafana** | mot de passe du compte `admin` | dépôt officiel Grafana Labs, Grafana, mot de passe `admin`, pare-feu |
| Grafana → compléments | Prometheus et/ou Loki | **Prometheus + node_exporter** (métriques du serveur) ; **Loki + Alloy** (logs du serveur) ; ajout automatique des sources de données dans Grafana |
| **Wazuh** | aucune (vérifie la mémoire) | script officiel Wazuh en tout-en-un (indexer, server, dashboard), récupération des mots de passe, pare-feu |

- Un mot de passe laissé vide est **généré automatiquement** (20 caractères).
- Si Grafana est **déjà installé**, le programme passe directement aux compléments.
- Si Zabbix ou Wazuh est **déjà installé**, le programme ne touche à rien.
- Prometheus et node_exporter n'écoutent que sur le serveur lui-même (`localhost`) : ils ne sont pas exposés sur le réseau.
- Loki garde ses données dans `/var/lib/loki` (la configuration livrée utilisait `/tmp`, vidé au redémarrage).

## Essayer sans rien installer

Le mode simulation pose toutes les questions et affiche les commandes qui seraient lancées.
Il ne demande pas les droits root et ne modifie rien.

```bash
bash install.sh --simulation
bash install.sh --simulation --distro rocky                # simuler une autre distribution
bash install.sh --simulation --distro ubuntu:26.04         # … avec une version précise
bash install.sh --simulation --deja-installe grafana       # simuler un Grafana déjà présent
```

Autres options : `--ascii` (affichage sans caractères spéciaux), `--aide`.

## Récapitulatifs et journaux

À côté de `install.sh` (donc sur la clé si vous la lancez depuis la clé) :

- `recaps/<serveur>_<date>.txt` : adresses, identifiants et mots de passe ;
- `recaps/<serveur>_wazuh-passwords.txt` : tous les comptes Wazuh ;
- `logs/install_<date>_<heure>.log` : le détail de chaque commande (mots de passe masqués).

> **Attention :** les récapitulatifs contiennent les mots de passe en clair. Sur une clé FAT32,
> les droits d'accès ne protègent rien : rangez la clé en lieu sûr, ou déplacez ces fichiers vers
> votre gestionnaire de mots de passe puis supprimez-les.

## Réseau filtré : réparation automatique

Juste après le choix de la distribution, le programme vérifie que les dépôts de paquets répondent.
Si ce n'est pas le cas, il cherche la cause puis essaie les solutions une par une, jusqu'à ce que ça marche.

**Diagnostic :** DNS, heure du serveur, accès HTTP et HTTPS au dépôt officiel (avec détection d'un
pare-feu comme FortiGate), IPv6, certificats, place sur le disque.

**Solutions essayées, dans l'ordre utile :**

| Solution | Quand | Ce qui change |
|---|---|---|
| DNS publics (1.1.1.1, 8.8.8.8) | le DNS ne répond pas | **temporaire** : le DNS d'origine est remis à la fin |
| Remise à l'heure | horloge décalée de plus de 5 min | heure corrigée, synchronisation NTP activée |
| IPv4 forcé | réseau IPv6 défaillant | `/etc/apt/apt.conf.d/99installeur-ipv4` ou `ip_resolve=4` dans `/etc/dnf/dnf.conf` |
| Nettoyage du cache | toujours | cache des paquets vidé |
| Dépôts officiels en HTTPS | toujours (en premier si le HTTP est bloqué) | dépôts de la distribution réécrits en HTTPS |
| Certificats racine | Debian/Ubuntu, erreur de certificat | paquet `ca-certificates` réinstallé |
| Proxy | en dernier, le programme demande son adresse | `/etc/apt/apt.conf.d/95installeur-proxy` ou `proxy=` dans `/etc/dnf/dnf.conf` |

- Les fichiers d'origine sont sauvegardés dans `/var/lib/installeur-supervision/sauvegardes/<date>/`.
- Si aucune solution ne marche, le programme remet les fichiers d'origine, explique quoi demander
  à l'administrateur réseau (par exemple l'application FortiGate bloquée), puis s'arrête.
- Avant chaque installation, il vérifie aussi que les sources externes répondent (Zabbix, Grafana,
  GitHub, Wazuh). Si l'une est bloquée, il s'arrête sans rien modifier.

Pour voir la réparation sans rien toucher : `bash install.sh --simulation --simuler-blocage`.

## En cas d'erreur

Le programme s'arrête à l'étape qui a échoué et affiche les dernières lignes du journal.
Corrigez le problème (le plus souvent : réseau, DNS, disque plein), puis relancez-le.
Les étapes de Zabbix peuvent être rejouées sans danger.

## Distributions prises en charge

Vérifié sur les sites officiels le 30/11/2026.

| | Debian | Ubuntu | Rocky Linux | AlmaLinux |
|---|---|---|---|---|
| **Zabbix 8.0 LTS** | 12, 13 | 24.04, 26.04 | 8, 9, 10 | 8, 9, 10 |
| **Grafana** et compléments | 12, 13 | 22.04, 24.04, 26.04 | 8, 9, 10 | 8, 9, 10 |
| **Wazuh 4.14** | sans garantie ¹ | 22.04, 24.04, 26.04 | 8, 9, 10 | 8, 9, 10 |

- Zabbix 8.0 demande PHP 8.2 et MariaDB 10.11 au minimum : **Ubuntu 22.04 est trop ancien**.
- Sur Rocky/AlmaLinux 8 et 9, le programme active lui-même les versions récentes de PHP et MariaDB
  fournies par la distribution.
- ¹ La documentation Wazuh ne cite pas Debian. Le programme le signale et propose d'essayer quand même.

## Mettre à jour les versions

Tout ce qui change avec le temps est regroupé en haut de `install.sh` :

- `ZBX_VERSION` : version de Zabbix (8.0, sortie le 05/11/2026, supportée jusqu'en 2029) ;
- `WAZUH_SCRIPT_URL` : adresse du script officiel Wazuh ;
- `SUPPORT` : versions de distribution acceptées pour chaque outil.

Prometheus, node_exporter, Grafana, Loki et Alloy prennent toujours la dernière version publiée.

> Revenir à Zabbix 7.0 ne se fait pas en changeant seulement `ZBX_VERSION` : vérifiez d'abord
> l'adresse du dépôt et les versions de PHP/MariaDB demandées sur zabbix.com/download.

> Si vous modifiez le fichier sous Windows, gardez des fins de ligne **LF** (Unix).
> Avec des fins de ligne Windows (CRLF), le script ne se lance pas (`$'\r': command not found`).
