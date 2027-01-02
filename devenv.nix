{
  inputs,
  config,
  lib,
  pkgs,
  ...
}:

let
  isDevShell = !config.devenv.isTesting;

  lintYamlPython = pkgs.python3.withPackages (ps: [
    ps.jsonschema
    ps.pyyaml
  ]);

  # Official static release binary instead of nixpkgs: no rebuild, and Renovate bumps it in the
  # "talos" group together with the cluster (version + sha256 of the release asset).
  # Other systems fall back to nixpkgs; scripts/validate-talos.sh tolerates a version mismatch.
  talosctl =
    let
      # renovate: datasource=github-release-attachments depName=siderolabs/talos
      version = "v1.15.0";
      sha256 = "609de34d0484df86edd70c75b6718e5de7260f11ca7b55cd68bc629d8fccd8da";
    in
    if pkgs.stdenv.hostPlatform.system == "x86_64-linux" then
      pkgs.runCommand "talosctl-${version}"
        {
          src = pkgs.fetchurl {
            url = "https://github.com/siderolabs/talos/releases/download/${version}/talosctl-linux-amd64";
            inherit sha256;
          };
          nativeBuildInputs = [ pkgs.installShellFiles ];
          meta.mainProgram = "talosctl";
        }
        ''
          install -Dm755 "$src" "$out/bin/talosctl"
          installShellCompletion --cmd talosctl \
            --bash <("$out/bin/talosctl" completion bash) \
            --fish <("$out/bin/talosctl" completion fish) \
            --zsh <("$out/bin/talosctl" completion zsh)
        ''
    else
      pkgs.talosctl;
in
{
  outputs.validate-talos = pkgs.writeShellApplication {
    name = "validate-talos";
    runtimeInputs = [
      pkgs.git
      pkgs.minijinja
      pkgs.yq-go
      talosctl
    ];
    text = ''exec "$(git rev-parse --show-toplevel)/scripts/validate-talos.sh" "$@"'';
  };

  profiles.deedee.module.env = {
    CLUSTER = "deedee";
  };

  env = lib.optionalAttrs isDevShell {
    ANSIBLE_USER_PASSWORD = config.secretspec.secrets.ANSIBLE_USER_PASSWORD;
    ARCANE_API_KEY = config.secretspec.secrets.ARCANE_API_KEY;
    AWS_ACCESS_KEY_ID = config.secretspec.secrets.AWS_ACCESS_KEY_ID;
    AWS_SECRET_ACCESS_KEY = config.secretspec.secrets.AWS_SECRET_ACCESS_KEY;
    TF_VAR_tfvars_passphrase = config.secretspec.secrets.TOFU_STATE_PASSPHRASE;
    TOFU_TFVARS = config.secretspec.secrets.TOFU_TFVARS;
    VAULT_TOKEN = config.secretspec.secrets.VAULT_TOKEN;
  };

  packages = lib.optionals isDevShell [
    pkgs.awscli2
    pkgs.fluxcd
    pkgs.helmfile
    pkgs.jq
    pkgs.just
    pkgs.k9s
    pkgs.kopia
    pkgs.kubectl
    pkgs.kubectl-node-shell
    pkgs.kustomize
    pkgs.minijinja
    pkgs.openbao
    pkgs.openssl
    pkgs.rclone
    talosctl
    pkgs.yamlfmt
    pkgs.yq-go
  ];

  languages = lib.optionalAttrs isDevShell {
    # pulls in ansible (with passlib, needed by password_hash), ansible-lint and
    # ansible-language-server
    ansible = {
      enable = true;
      lsp.enable = true;
    };
    helm = {
      enable = true;
      package = inputs.nixpkgs-stable.legacyPackages.x86_64-linux.kubernetes-helm;
      lsp.enable = true;
      plugins = [ "helm-diff" ];
    };
    nix = {
      enable = true;
      lsp.enable = true;
    };
    opentofu = {
      enable = true;
      lsp.enable = true;
    };
    shell = {
      enable = true;
      lsp.enable = true;
    };
  };

  git-hooks = {
    excludes = [ "\\.lock$" ];
    hooks = {
      actionlint = {
        enable = true;
        args = [
          "-config-file"
          ".forgejo/actionlint.yaml"
        ];
        files = ".forgejo/workflows/.+\.yaml";
      };
      # upstream entry lints the whole repo, which trips over kubernetes
      # manifests - scope it to the ansible directory instead
      ansible-lint = {
        enable = true;
        entry = "${pkgs.ansible-lint}/bin/ansible-lint -c ansible/.ansible-lint --yamllint-file ansible/.yamllint ansible";
        files = "^ansible/";
        pass_filenames = false;
      };
      check-json.enable = true;
      commitizen = {
        enable = true;
        package = pkgs.commitizen.overridePythonAttrs (old: {
          doCheck = false;
          # nixpkgs has deprecated 3.x, commitizen still pins <2
          pythonRelaxDeps = (old.pythonRelaxDeps or [ ]) ++ [ "deprecated" ];
        });
      };
      markdownlint.enable = true;
      shellcheck = {
        enable = true;
        args = [ "-x" ];
        excludes = [ ".envrc" ];
      };
      terraform-format.enable = true;
      tflint.enable = true;
      yamlfmt.enable = true;
      yamllint.enable = true;
      zizmor = {
        enable = true;
        args = [
          "-c"
          ".forgejo/zizmor.yaml"
        ];
        name = "zizmor";
        package = pkgs.zizmor;
        entry = "${pkgs.lib.getExe pkgs.zizmor}";
        files = ".forgejo/workflows/.+\.yaml";
      };

      check-case-conflicts.enable = true;
      check-executables-have-shebangs.enable = true;
      check-merge-conflicts.enable = true;
      check-shebang-scripts-are-executable = {
        enable = true;
        excludes = [ "\\.j2$" ];
      };
      end-of-file-fixer.enable = true;
      fix-byte-order-marker.enable = true;
      mixed-line-endings.enable = true;
      trim-trailing-whitespace.enable = true;

      deadnix.enable = true;
      nixfmt.enable = true;
      just-fmt = {
        enable = true;
        name = "just-fmt";
        entry = "${pkgs.writeShellScript "just-fmt" ''
          rc=0
          for f in "$@"; do
            ${pkgs.lib.getExe pkgs.just} --fmt --check --justfile "$f" || rc=1
          done
          exit "$rc"
        ''}";
        files = "(^|/)(\\.justfile|[^/]+\\.just)$";
      };

      # custom linters
      lint-charts-for-oci = {
        enable = true;
        entry = "./scripts/lint-charts-for-oci.sh";
        args = [
          "-q"
        ];
      };
      # CI runs it in .forgejo/workflows/validate-talos.yaml (outputs.validate-talos), only on
      # Talos changes, so the lint job never fetches talosctl
      validate-talos = {
        enable = isDevShell;
        entry = "./scripts/validate-talos.sh";
        files = "^(talos/|devenv\\.nix$)";
        pass_filenames = false;
        extraPackages = [
          pkgs.minijinja
          pkgs.yq-go
          talosctl
        ];
      };
      render-clusters = {
        enable = true;
        entry = "./scripts/render-clusters.sh";
        files = "^(kubernetes/|scripts/render-clusters\\.sh$|devenv\\.nix$)";
        pass_filenames = false;
        extraPackages = [
          pkgs.fluxcd
          pkgs.kubeconform
          pkgs.yq-go
        ];
      };
      lint-secrets = {
        enable = true;
        entry = "./scripts/lint-secrets.sh";
        always_run = true;
        pass_filenames = false;
        extraPackages = [ pkgs.gitleaks ];
      };
      lint-yaml-schemas = {
        enable = true;
        entry = "${lintYamlPython}/bin/python3 ./scripts/lint-yaml-schemas.py";
        always_run = true;
        pass_filenames = false;
        extraPackages = [ lintYamlPython ];
      };
    };
  };

  enterShell = lib.optionalString isDevShell ''
    export ROOT_DIR="$(git rev-parse --show-toplevel)"
    export MINIJINJA_CONFIG_FILE="$ROOT_DIR/.minijinja.toml"
    export VAULT_ADDR=https://bao.ajgon.casa

    # admin client configs live in tmpfs, never in the checkout (same path as .just/cluster.just)
    if [ -n "''${XDG_RUNTIME_DIR:-}" ]; then
      cfg="$XDG_RUNTIME_DIR/home-ops/$CLUSTER"
      install -d -m 0700 "$XDG_RUNTIME_DIR/home-ops" "$cfg"
      for f in kubeconfig talosconfig; do
        if [ -e "$ROOT_DIR/talos/$CLUSTER/$f" ]; then
          printf '\n\033[1;31mWARNING: talos/%s/%s holds admin credentials on disk, delete it\033[0m\n\n' "$CLUSTER" "$f" >&2
        fi
      done
    else
      cfg="$ROOT_DIR/talos/$CLUSTER"
    fi
    for f in kubeconfig:KUBECONFIG talosconfig:TALOSCONFIG; do
      if (umask 077 && ${pkgs.lib.getExe pkgs.openbao} kv get -field="''${f#*:}" "$CLUSTER/talos" > "$cfg/''${f%:*}.new"); then
        mv "$cfg/''${f%:*}.new" "$cfg/''${f%:*}"
        export "''${f#*:}=$cfg/''${f%:*}"
      else
        rm -f "$cfg/''${f%:*}.new"
      fi
    done

    # admin client certs (1y TTL) are not auto-renewed and nothing in the cluster alerts on the talosconfig one
    _cert_warn() {
      local crt end
      crt="$(${pkgs.lib.getExe pkgs.yq-go} -r "$2" "$3" 2>/dev/null | base64 -d 2>/dev/null)" || return 0
      end="$(${pkgs.lib.getExe pkgs.openssl} x509 -noout -enddate <<< "$crt" 2>/dev/null | cut -d= -f2)"
      [ -n "$end" ] || return 0
      ${pkgs.lib.getExe pkgs.openssl} x509 -noout -checkend 2592000 <<< "$crt" > /dev/null 2>&1 && return 0
      printf '\n\033[1;31mWARNING: %s client certificate expires %s, run: just talos renew-certs\033[0m\n\n' "$1" "$end" >&2
    }
    _cert_warn talosconfig '.contexts[.context].crt' "$cfg/talosconfig"
    _cert_warn kubeconfig '.["current-context"] as $c | (.contexts[] | select(.name == $c) | .context.user) as $u
      | .users[] | select(.name == $u) | .user["client-certificate-data"]' "$cfg/kubeconfig"
    unset -f _cert_warn
    unset cfg f

    # opentofu
    echo "$TOFU_TFVARS" > "$ROOT_DIR/opentofu/terraform.tfvars"
  '';
}
