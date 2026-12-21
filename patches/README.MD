## How to run

SSH into your TAK Server. Download the patch to a file and read it first. Then run the file as root:

    curl -fsSLo fix-caddy-renewal.sh https://raw.githubusercontent.com/takwerx/tak-server-installer/main/patches/fix-caddy-renewal.sh
    less fix-caddy-renewal.sh
    sudo bash fix-caddy-renewal.sh

Do not pipe the download straight into `bash`: a download that stops half way would run half a script, and you would not have seen what it does.
