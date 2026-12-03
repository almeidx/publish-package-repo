# Arch has every tool in its repositories: repo-add (pacman), createrepo_c, rpm, dpkg and rclone.
FROM archlinux:base
RUN pacman -Syu --noconfirm createrepo_c dpkg rclone rpm-tools && pacman -Scc --noconfirm
COPY publish.sh /publish.sh
ENTRYPOINT ["/publish.sh"]
