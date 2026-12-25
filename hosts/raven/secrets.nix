{ ... }:

{
  sops.defaultSopsFile = ../../secrets/raven.yaml;
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
  sops.secrets.foyer_jwt_secret = {
    owner = "foyer";
  };

  # OpenRouter key for opencode — pulled from the shared secret file (raven's
  # default sops file is raven.yaml, so override sopsFile just for this one).
  sops.secrets.openrouter_key = {
    sopsFile = ../../secrets/shared.yaml;
    owner = "droid";
    mode = "0400";
  };

  # construct (services.constructLife): Anthropic API for in-app agents, Basic-auth password for the private F-Droid
  # repo at /fdroid/repo, and the culture sync's Seerr and Jellyfin keys. Same values as harbor.yaml.
  sops.secrets.anthropic_key = {
    owner = "droid";
    mode = "0400";
  };
  sops.secrets.fdroid_password = {
    owner = "droid";
    mode = "0400";
  };
  sops.secrets.seerr_api_key = {
    owner = "droid";
    mode = "0400";
  };
  sops.secrets.jellyfin_api_key = {
    owner = "droid";
    mode = "0400";
  };

  # construct: AES-256-GCM key for the credentials Settings > Accounts stores in its DB (Radicale password, iCal feed address,
  # Immich key). Kept out of /var/lib/construct and its backups; recoverable from this file with Daniel's age key.
  sops.secrets.construct_secrets_key = {
    sopsFile = ../../secrets/construct-secrets.yaml; # own file (raven + daniel), so adding it didn't need to reopen raven.yaml
    owner = "droid";
    mode = "0400";
  };

  # foyer's own key on the phone, which can only print temperatures (phone-temps.sh).
  sops.secrets.foyer_phone_ssh_key = {
    sopsFile = ../../secrets/raven-foyer-phone.yaml;
    owner = "foyer";
    mode = "0400";
  };

  # construct backup (modules/construct-backup.nix): private ed25519 key that pushes to harbor's construct-backup
  # account (rrsync -wo); its public half is services.constructBackup.receive.authorizedKey in hosts/harbor.
  sops.secrets.construct_backup_ssh_key = {
    sopsFile = ../../secrets/construct-backup.yaml; # own file (raven + daniel), so adding it didn't need to reopen raven.yaml
    owner = "droid";
    mode = "0400";
  };
}
