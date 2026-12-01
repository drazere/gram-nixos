{ mobile-nixos
, fetchFromGitHub
, buildPackages
, ...
}:

# Same kernel as postmarketOS linux-postmarketos-qcom-sm7125.
# config.aarch64 is pmOS' config-postmarketos-qcom-sm7125.aarch64 (built with clang there;
# we build with gcc, `make oldconfig` adapts it).
mobile-nixos.kernel-builder {
  version = "6.14.7";
  configfile = ./config.aarch64;

  src = fetchFromGitHub {
    owner = "sm7125-mainline";
    repo = "linux";
    rev = "sm7125-6.14.7-r2";
    hash = "sha256-xzWNvWg5S4nQRXPvJT8g/CArBzKtnnWbs+3trmPAX6s=";
  };

  # drm/msm generates headers with python
  nativeBuildInputs = [ buildPackages.python3 ];

  isModular = true;
  # Uncompressed Image: required for the EFI stub / UKI.
  isCompressed = false;
}
