# Mealie + Tandoor quick start

**Author:** netgeek1 & Claude (Anthropic)

1. Run the installer and choose **1**:

   ```bash
   chmod +x mealie-tandoor-installer.sh
   sudo ./mealie-tandoor-installer.sh
   ```

2. Answer the questions. Enter accepts the suggestion.
3. Note the admin password shown on screen. It works in both apps, user `admin`.
4. Open **Mealie** at `http://<host>:9925` and **Tandoor** at `http://<host>:9926`. Tandoor asks a few setup questions on first sign-in.
5. To import from Instagram, open the **importer** at `http://<host>:9927`, sign in with the same account, and paste one or more links, or a caption. You check each recipe before it is saved.

Upgrading from an earlier version: `sudo ./mealie-tandoor-installer.sh --apply`

Later:

| To | Run |
|---|---|
| Open the menu | `sudo mealie-tandoor` |
| See addresses and state | `sudo mealie-tandoor --status` |
| Set a new admin password in both apps | `sudo mealie-tandoor --password` |
| Update both, with automatic rollback | `sudo mealie-tandoor --update` |
| Import Instagram recipes in the terminal | `sudo mealie-tandoor --import LINK [LINK...]` |
| Redo recipes that came over wrong | `sudo mealie-tandoor --import --replace LINK [LINK...]` |
| Split ingredients and clean up recipes you have | `sudo mealie-tandoor --clean-recipes` |
| Exchange recipes with Paprika 3 | Importer page, section **Paprika Recipe Manager** |
| Apply a cleaned-up recipe file | `sudo mealie-tandoor --clean-recipes`, then choose the file on the page it names |
| Import a file with links | `sudo mealie-tandoor --import - < links.txt` |
| Back up | `sudo mealie-tandoor --backup` |
| Back up every night | `sudo mealie-tandoor --set BACKUP_SCHEDULE 03:07`, then `--apply` |
| Use your wildcard certificate | Menu 2 > 3, mode `files` |
| Keep only one app (its data stays) | `sudo mealie-tandoor --set TANDOOR_ENABLED no`, then `--apply` |

"Bad Request (400)" in Tandoor? It was opened at a name it does not know. Menu **A** (Addresses) shows the name and lets you accept it.
