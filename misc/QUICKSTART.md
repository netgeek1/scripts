# QUICKSTART - ssh-user-toolkit.sh 1.0.0

Author: netgeek1 & Claude (Anthropic)

```bash
sudo install -m 0755 ssh-user-toolkit.sh /usr/local/sbin/ssh-user-toolkit.sh

# 1. See where you stand (read-only)
sudo ssh-user-toolkit.sh verify --debug

# 2. Create your admin user with keys (from GitHub or a file)
sudo ssh-user-toolkit.sh add-user -u matt --sudo --github netgeek1
#    or: --key-file ~/id_ed25519.pub   (or omit to paste keys, then Ctrl+D)

# 3. Enforce the baseline. Keep this session open, test a NEW login, type KEEP.
sudo ssh-user-toolkit.sh deploy

# Something wrong? It auto-reverts after 5 minutes, or run:
sudo ssh-user-toolkit.sh rollback
```

Passphrases (no root needed):

```bash
ssh-user-toolkit.sh genpass                 # 6 words, NIST
ssh-user-toolkit.sh genpass -p pci -n 5     # 5 passphrases, PCI profile
ssh-user-toolkit.sh genpass 8 _ DOD         # old positional style still works
ssh-user-toolkit.sh genpass -q              # bare output for scripts
```

Interactive menu: `sudo ssh-user-toolkit.sh`

Unattended (e.g. Ansible/cloud-init) - no prompts and no rollback timer:

```bash
sudo ssh-user-toolkit.sh add-user -u svc --no-sudo --key-file /tmp/svc.pub --password none
sudo ssh-user-toolkit.sh deploy --yes --no-rollback
```
