#!/bin/bash

BOOTSTRAP_GH_USER=""
BOOTSTRAP_KUBE_NODE=false
BOOTSTRAP_REBOOT=false
BOOTSTRAP_GPU=false
BOOTSTRAP_SKIP_HOSTS=false
BOOTSTRAP_SKIP_ZSH=false
BOOTSTRAP_VERBOSE=false
BOOTSTRAP_WIREGUARD=false

BOOTSTRAP_NVIDIA_DRIVER_VERSION=580

IFS=" "
KEEP_ZSHRC="yes"
# Resolve config paths from the script location so it works from any directory
SCRIPT_DIR="$( cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P )"
HOSTS_CONFIG_PATH="${SCRIPT_DIR}/hosts"
SSH_CONFIG_PATH="${SCRIPT_DIR}/ssh"
ZSH_CONFIG_PATH="${SCRIPT_DIR}/zsh"


# Usage: print_usage [exit_code]
print_usage() {
    printf "Usage: %s [options...]\n" "$(basename "$0")"
    printf "    -g, --github-user <username>    Github user to use for ssh configuration\n"
    printf "    -h, --help                      Display this dialogue\n"
    printf "    -k, --kubernetes                Install and configure for use as as kubernetes node\n"
    printf "    -n, --name <name>               Configure hostname\n"
    printf "    -r, --reboot                    Reboot when finished\n"
    printf "    -v, --verbose                   Print extra logs\n"
    printf "    --gpu                           Install NVIDIA GPU drivers\n"
    printf "    --skip-hosts-configuration      Dont configure hosts file with custom hosts\n"
    printf "    --skip-zsh                      Skips ZSH installation\n"
    exit "${1:-1}"
}

print_header() {
    printf "=====================================================\n"    
    printf "=====================================================\n"
    printf "=== ____==============_====== _======================\n"
    printf "===| __ )==___===___=| |_=___| |_=_=__=__=_=_=__=====\n"
    printf "===|  _ \ / _ \ / _ \| __/ __| __| '__/ _\` | '_\ ===\n"
    printf "===| |_) | (_) | (_) | |_\__ \ |_| | | (_| | |_) |===\n"
    printf "===|____/ \___/ \___/ \__|___/\__|_|  \__,_| .__/ ===\n"
    printf "===========================================|_|=======\n"
    printf "=====================================================\n"    
    printf "=====================================================\n"
}

while test $# -gt 0; do
    case "$1" in
        -h|--help)
            print_usage 0
            ;;
        -g|--github-user)
            shift
            if test $# -eq 0; then
                echo "Missing value for --github-user" >&2
                print_usage
            fi
            BOOTSTRAP_GH_USER=$1
            shift
            ;;
        -k|--kubernetes)
            BOOTSTRAP_KUBE_NODE=true
            shift
            ;;
        -n|--name)
            shift
            if test $# -eq 0; then
                echo "Missing value for --name" >&2
                print_usage
            fi
            BOOTSTRAP_HOSTNAME=$1
            shift
            ;;
        -r|--reboot)
            BOOTSTRAP_REBOOT=true
            shift
            ;;
        -v|--verbose)
            BOOTSTRAP_VERBOSE=true
            shift
            ;;
        --gpu)
            BOOTSTRAP_GPU=true
            shift
            ;;
        --skip-hosts-configuration)
            BOOTSTRAP_SKIP_HOSTS=true
            shift
            ;;
        --skip-zsh)
            BOOTSTRAP_SKIP_ZSH=true
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            print_usage
            ;;
    esac
done

print_header

# Detect the distro family (debian = Debian/Ubuntu and derivatives, arch = Arch and derivatives)
detect_distro() {
    local ids
    ids=" $(. /etc/os-release; echo "${ID} ${ID_LIKE}") "
    case "$ids" in
        *" arch "*)                  DISTRO_FAMILY="arch" ;;
        *" debian "*|*" ubuntu "*)   DISTRO_FAMILY="debian" ;;
        *)
            echo "Unsupported distribution:${ids}" >&2
            exit 1
            ;;
    esac
}

# Refresh package metadata. On Arch this is a full upgrade, because a bare
# "pacman -Sy" followed by installs is an unsupported partial upgrade.
pkg_update() {
    case "$DISTRO_FAMILY" in
        arch)   sudo pacman -Syu --noconfirm ;;
        debian) sudo apt-get update ;;
    esac
}

pkg_install() {
    case "$DISTRO_FAMILY" in
        arch)   sudo pacman -S --needed --noconfirm "$@" ;;
        debian) sudo apt-get install -y "$@" ;;
    esac
}

pkg_upgrade() {
    case "$DISTRO_FAMILY" in
        arch)   sudo pacman -Syu --noconfirm ;;
        debian) sudo apt-get update && sudo apt-get upgrade -y ;;
    esac
}

# Ubuntu only: its AppArmor stacking breaks containers started by containerd under
# kubernetes, so install a permissive cri-containerd.apparmor.d profile.
fix_containerd_apparmor_stacking() {
    local profile="/etc/apparmor.d/cri-containerd.apparmor.d"

    [[ "$(. /etc/os-release; echo "${ID}")" == "ubuntu" ]] || return 0
    command -v apparmor_parser >/dev/null 2>&1 || return 0
    [[ -d /etc/apparmor.d ]] || return 0

    echo "Fixing containerd apparmor stacking"
    sudo rm -f /etc/sysctl.d/99-apparmor-unconfined.conf /etc/sysctl.d/99-apparmor-unpriv-userns.conf

    sudo tee "$profile" > /dev/null <<'EOF'
#include <tunables/global>

profile cri-containerd.apparmor.d flags=(attach_disconnected,mediate_deleted) {
  #include <abstractions/base>

  network,
  capability,
  file,
  umount,

  signal (receive) peer=unconfined,
  signal (receive) peer=runc,
  signal (receive) peer=crun,
  signal (send,receive) peer=cri-containerd.apparmor.d,
  signal (send,receive) peer=cri-containerd.apparmor.d//&unconfined,

  ptrace (trace,tracedby,read,readby) peer=cri-containerd.apparmor.d,
  ptrace (trace,tracedby,read,readby) peer=cri-containerd.apparmor.d//&unconfined,

  deny @{PROC}/* w,
  deny /sys/[^f]*/** wklx,
  deny /sys/f[^s]*/** wklx,
  deny /sys/fs/[^c]*/** wklx,
  deny /sys/fs/c[^g]*/** wklx,
  deny /sys/fs/cg[^r]*/** wklx,
  deny /sys/firmware/** rwklx,
  deny /sys/kernel/security/** rwklx,
}
EOF

    sudo apparmor_parser -r "$profile"
}

detect_distro

if $BOOTSTRAP_VERBOSE; then
    echo "Detected distribution family: ${DISTRO_FAMILY}"

    if [[ ! -z "${BOOTSTRAP_GH_USER}" ]]; then
        echo "Will configure ssh with keys from ${BOOTSTRAP_GH_USER}"
    fi

    if [[ ! -z "${BOOTSTRAP_HOSTNAME}" ]]; then
        echo "Set to configure name to ${BOOTSTRAP_HOSTNAME}"
    fi

    if $BOOTSTRAP_GPU ; then
        echo "Installing GPU driver version ${BOOTSTRAP_NVIDIA_DRIVER_VERSION}"
    fi

    if $BOOTSTRAP_SKIP_HOSTS ; then
        echo "Will not configure hosts"
    fi

    if $BOOTSTRAP_SKIP_ZSH ; then
        echo "Will not install ZSH"
    fi

    if $BOOTSTRAP_KUBE_NODE ; then
        echo "Marked kubernetes packages for installation"
    fi

    if $BOOTSTRAP_REBOOT ; then
        echo "Will reboot when finished"
    fi
fi


pkg_update
sudo systemctl daemon-reload

echo "Setting timezone"
sudo timedatectl set-timezone America/Los_Angeles

if [[ ! -z "${BOOTSTRAP_HOSTNAME}" ]]; then
    echo "Setting hostname to ${BOOTSTRAP_HOSTNAME}"
    sudo hostnamectl set-hostname ${BOOTSTRAP_HOSTNAME}
fi

# Adding entries to the host file
if ! $BOOTSTRAP_SKIP_HOSTS ; then
    chmod +x "$HOSTS_CONFIG_PATH/configureHosts.sh"
    sudo "$HOSTS_CONFIG_PATH/configureHosts.sh"
fi

# Set up SSH server with auth keys from github
echo "Configuring ssh"
if [[ "$DISTRO_FAMILY" == "arch" ]]; then
    pkg_install openssh curl git
fi
if [[ ! -z "${BOOTSTRAP_GH_USER}" ]]; then
    echo "Pulling auth keys from github user ${BOOTSTRAP_GH_USER}"
    if [[ "$DISTRO_FAMILY" == "arch" ]]; then
        # ssh-import-id is not in the Arch repos, so fetch the public keys directly
        mkdir -p ~/.ssh && chmod 700 ~/.ssh
        curl -fsSL "https://github.com/${BOOTSTRAP_GH_USER}.keys" >> ~/.ssh/authorized_keys
        chmod 600 ~/.ssh/authorized_keys
    else
        ssh-import-id-gh $BOOTSTRAP_GH_USER
    fi
fi
sudo cp "$SSH_CONFIG_PATH/sshd_config" /etc/ssh/sshd_config
sudo systemctl daemon-reload && sudo systemctl enable sshd && sudo systemctl restart sshd

# Install some packages
if [[ "$DISTRO_FAMILY" == "arch" ]]; then
    pkg_install \
        ca-certificates \
        curl \
        git \
        gnupg \
        nfs-utils \
        net-tools \
        iperf \
        mergerfs \
        pigz
else
    pkg_install \
        ca-certificates \
        curl \
        apt-transport-https \
        ca-certificates \
        curl \
        gpg \
        nfs-common \
        net-tools \
        iperf \
        mergerfs \
        pigz
fi

# Third party apt repositories (docker, nvidia, kubernetes). Arch ships all of
# these in its own repos, so nothing is added there.
if [[ "$DISTRO_FAMILY" == "debian" ]]; then
# Setup repository for docker
sudo install -c -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
  sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg \
&& curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list

curl -fsSL https://pkgs.k8s.io/core:/stable:/v1.35/deb/Release.key | sudo gpg --yes --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo 'deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/v1.35/deb/ /' | sudo tee /etc/apt/sources.list.d/kubernetes.list

sudo apt-get update
fi

if ${BOOTSTRAP_GPU} ; then
    if [[ "$DISTRO_FAMILY" == "arch" ]]; then
        # Arch is rolling, so BOOTSTRAP_NVIDIA_DRIVER_VERSION is not used here.
        # Use the prebuilt module for the stock kernel, DKMS for any other kernel.
        if pacman -Qq linux > /dev/null 2>&1; then
            pkg_install nvidia-open nvidia-utils
        else
            pkg_install dkms nvidia-open-dkms nvidia-utils
        fi
        pkg_install nvidia-container-toolkit nvtop
    else
        sudo ubuntu-drivers install --gpgpu nvidia:${BOOTSTRAP_NVIDIA_DRIVER_VERSION}-server
        sudo apt install \
            nvidia-utils-${BOOTSTRAP_NVIDIA_DRIVER_VERSION}-server \
            libnvidia-encode-${BOOTSTRAP_NVIDIA_DRIVER_VERSION}-server \
            libnvidia-decode-${BOOTSTRAP_NVIDIA_DRIVER_VERSION}-server \
            nvidia-container-toolkit \
            nvtop
    fi

    sudo nvidia-ctk runtime configure --runtime=docker
fi



# Install docker
echo "Installing docker..."
if [[ "$DISTRO_FAMILY" == "arch" ]]; then
    pkg_install docker docker-buildx docker-compose containerd
    sudo systemctl enable --now docker
else
    pkg_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# Install kubernetes  
if $BOOTSTRAP_KUBE_NODE ; then
    # Necessary configuration for containerd to work
    echo "Disabling swap"
    sudo swapoff -a

    echo "Configuring containerd for kubernetes"
    sudo mkdir -p /etc/containerd/
    containerd config default | sudo tee /etc/containerd/config.toml
    sudo sed -i 's/SystemdCgroup \= false/SystemdCgroup \= true/g' /etc/containerd/config.toml
    fix_containerd_apparmor_stacking

    echo "Installing kubernetes"  
    if [[ "$DISTRO_FAMILY" == "arch" ]]; then
        pkg_install kubelet kubeadm kubectl cni-plugins conntrack-tools ethtool socat
        # Equivalent of apt-mark hold: stop pacman upgrading them unasked
        if ! grep -q '^IgnorePkg.*kubeadm' /etc/pacman.conf; then
            sudo sed -i '/^\[options\]/a IgnorePkg = kubelet kubeadm kubectl' /etc/pacman.conf
        fi
    else
        pkg_install kubelet kubeadm kubectl
        sudo apt-mark hold kubelet kubeadm kubectl
    fi
    sudo systemctl enable --now kubelet

    sudo chmod 777 /var/run/docker.sock
fi

if ! $BOOTSTRAP_SKIP_ZSH ; then
    # Install and configure zsh and plugins
    echo "Installing and configuring zsh..." 
    pkg_install zsh
    sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended
    git clone https://github.com/zsh-users/zsh-autosuggestions ${ZSH_CUSTOM:-~/.oh-my-zsh/custom}/plugins/zsh-autosuggestions
    git clone --depth 1 -- https://github.com/marlonrichert/zsh-autocomplete.git  ${ZSH_CUSTOM:-~/.oh-my-zsh/custom}/plugins/zsh-autocomplete
    git clone https://github.com/zsh-users/zsh-syntax-highlighting.git ${ZSH_CUSTOM:-~/.oh-my-zsh/custom}/plugins/zsh-syntax-highlighting
    cp "$ZSH_CONFIG_PATH/zshrc" ~/.zshrc
    if [[ -d "$ZSH_CONFIG_PATH/themes" ]]; then
        cp "$ZSH_CONFIG_PATH"/themes/* "${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}/themes"
    fi

    # Set the default shell to zsh
    sudo chsh -s "$(which zsh)" $USER
fi

pkg_upgrade

echo "Finished installing"
if  $BOOTSTRAP_REBOOT ; then
    echo "Rebooting in 5 seconds..."
    sleep 5
    sudo reboot
fi
