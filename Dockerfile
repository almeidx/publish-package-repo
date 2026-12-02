# Arch has every tool in its repositories: repo-add (pacman), createrepo_c, rpm and rclone.
FROM archlinux:base
RUN pacman -Syu --noconfirm createrepo_c rclone rpm-tools && pacman -Scc --noconfirm
COPY publish.sh /publish.sh
ENTRYPOINT ["/publish.sh"]
