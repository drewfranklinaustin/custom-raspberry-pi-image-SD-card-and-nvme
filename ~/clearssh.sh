cat << 'EOF' > ~/clearssh.sh
#!/data/data/com.termux/files/usr/bin/bash

SSH_DIR="$HOME/.ssh"

if [ ! -d "$SSH_DIR" ]; then
    echo "No ~/.ssh directory found."
    exit 1
fi

echo "Current files in ~/.ssh:"
ls -1 "$SSH_DIR"
echo "------------------------"
echo "1) Delete a specific key pair"
echo "2) Clear known_hosts"
echo "3) Unload keys from ssh-agent"
echo "4) Wipe ALL files in ~/.ssh"
echo "5) Cancel"
read -p "Choose an option [1-5]: " choice

case $choice in
    1)
        read -p "Enter key name (e.g., id_ed25519): " keyname
        if [ -f "$SSH_DIR/$keyname" ] || [ -f "$SSH_DIR/$keyname.pub" ]; then
            rm -f "$SSH_DIR/$keyname" "$SSH_DIR/$keyname.pub"
            echo "Deleted $keyname and $keyname.pub."
        else
            echo "Key '$keyname' not found."
        fi
        ;;
    2)
        rm -f "$SSH_DIR/known_hosts" "$SSH_DIR/known_hosts.old"
        echo "Cleared known_hosts."
        ;;
    3)
        ssh-add -D 2>/dev/null || echo "ssh-agent is not running or has no keys."
        ;;
    4)
        read -p "Are you sure you want to delete EVERYTHING in ~/.ssh? (y/N): " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
            rm -rf "$SSH_DIR"/*
            echo "All SSH files wiped."
        else
            echo "Aborted."
        fi
        ;;
    *)
        echo "Cancelled."
        ;;
esac
EOF
chmod +x ~/clearssh.sh
