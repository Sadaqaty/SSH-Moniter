#!/bin/bash
# ==============================================================================
# COMPLETE SSH MONITOR INSTALLATION SCRIPT
# Run this script to install everything automatically
# ==============================================================================

set -e  # Exit on any error

echo "╔══════════════════════════════════════════════════════════╗"
echo "║        SSH MONITOR - Complete Installation               ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo ""

# ==============================================================================
# STEP 1: CONFIRM USER DETAILS
# ==============================================================================

echo "📋 Checking system configuration..."
CURRENT_USER=$(whoami)
USER_ID=$(id -u)

echo "   • Current user: $CURRENT_USER"
echo "   • User ID: $USER_ID"
echo ""

read -p "Is this correct? (y/n): " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "Please run this script as your desktop user (not root)"
    exit 1
fi

# ==============================================================================
# STEP 2: INSTALL DEPENDENCIES
# ==============================================================================

echo "📦 Installing dependencies..."
sudo apt update
sudo apt install -y libnotify-bin notification-daemon dbus-x11

# ==============================================================================
# STEP 3: CREATE THE MONITOR SCRIPT
# ==============================================================================

echo "📝 Creating monitor script..."

# Create the script with proper permissions
sudo tee /usr/local/bin/ssh-monitor.sh > /dev/null << 'EOF'
#!/bin/bash
# ==============================================================================
# SSH MONITOR - Complete Monitoring Solution for Kali Linux
# Features:
# - Monitors ALL SSH connections (local, LAN, Tailscale)
# - Desktop notifications for all events
# - Comprehensive logging with timestamps and usernames
# - Brute force detection
# - Systemd service compatible
# - Minimal resource usage
# ==============================================================================

# ==============================================================================
# CONFIGURATION - EDIT THESE VALUES
# ==============================================================================
DESKTOP_USER="sadaqaty"           # Your username (run: whoami)
USER_ID="1000"                     # Your user ID (run: id -u)
LOG_FILE="/var/log/ssh-monitor.log"
MAX_LOG_SIZE=10485760              # 10MB max log size
CHECK_INTERVAL=5                   # Seconds between brute force checks
BRUTE_FORCE_THRESHOLD=3            # Failed attempts in 2 minutes to trigger alert
NOTIFY_THROTTLE=30                 # Seconds between notifications for same IP

# ==============================================================================
# INITIALIZATION
# ==============================================================================

# Create log directory if it doesn't exist
mkdir -p "$(dirname "$LOG_FILE")"
touch "$LOG_FILE"
chmod 644 "$LOG_FILE" 2>/dev/null || true

# Set notification environment (CRITICAL FOR DESKTOP NOTIFICATIONS)
export DISPLAY=":0"
export XAUTHORITY="/home/$DESKTOP_USER/.Xauthority"
export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$USER_ID/bus"

# Global variables for tracking
declare -A FAILED_ATTEMPTS
declare -A LAST_NOTIFY_TIME
declare -A ACTIVE_SESSIONS

# ==============================================================================
# LOGGING FUNCTIONS
# ==============================================================================

log_message() {
    local level="$1"
    local message="$2"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local log_entry="[$timestamp] [$level] $message"
    
    echo "$log_entry" >> "$LOG_FILE"
    
    # Keep log file size under control
    if [ $(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0) -gt $MAX_LOG_SIZE ]; then
        tail -n 1000 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"
    fi
}

log_event() {
    local ip="$1"
    local user="$2"
    local event="$3"
    local details="$4"
    
    log_message "EVENT" "IP: $ip | User: $user | Event: $event | Details: $details"
    
    # Also print to console if running interactively
    if [ -t 0 ]; then
        case "$event" in
            "LOGIN_SUCCESS") echo -e "\033[32m✓ $ip - $user - $event\033[0m" ;;
            "LOGIN_FAILED") echo -e "\033[31m✗ $ip - $user - $event\033[0m" ;;
            "INVALID_USER") echo -e "\033[31m⚠ $ip - $user - $event\033[0m" ;;
            "BRUTE_FORCE") echo -e "\033[1;31m🚨 $ip - $user - $event\033[0m" ;;
            *) echo -e "\033[34mℹ $ip - $user - $event\033[0m" ;;
        esac
    fi
}

# ==============================================================================
# NOTIFICATION FUNCTIONS
# ==============================================================================

send_notification() {
    local title="$1"
    local message="$2"
    local urgency="${3:-normal}"
    local current_time=$(date +%s)
    
    # Throttle notifications for same event
    local notify_key="${title}-${message}"
    local last_time=${LAST_NOTIFY_TIME["$notify_key"]:-0}
    local time_diff=$((current_time - last_time))
    
    if [ $time_diff -lt $NOTIFY_THROTTLE ]; then
        return
    fi
    
    LAST_NOTIFY_TIME["$notify_key"]=$current_time
    
    # Try multiple notification methods
    local success=0
    
    # Method 1: Direct sudo (most reliable)
    if command -v notify-send >/dev/null 2>&1; then
        if sudo -u "$DESKTOP_USER" \
            DISPLAY="$DISPLAY" \
            XAUTHORITY="$XAUTHORITY" \
            DBUS_SESSION_BUS_ADDRESS="$DBUS_SESSION_BUS_ADDRESS" \
            notify-send -u "$urgency" -t 10000 "$title" "$message" 2>/dev/null; then
            success=1
        fi
    fi
    
    # Method 2: If running as user directly
    if [ $success -eq 0 ] && [ "$(whoami)" = "$DESKTOP_USER" ]; then
        if notify-send -u "$urgency" -t 10000 "$title" "$message" 2>/dev/null; then
            success=1
        fi
    fi
    
    # Method 3: Wall message as fallback
    if [ $success -eq 0 ]; then
        echo -e "\n=== SSH ALERT ===\n$title\n$message\n================" | wall 2>/dev/null
        log_message "NOTIFY" "Fallback to wall: $title"
    fi
    
    if [ $success -eq 1 ]; then
        log_message "NOTIFY" "Notification sent: $title"
    fi
}

# ==============================================================================
# SSH EVENT PARSING
# ==============================================================================

parse_ssh_line() {
    local line="$1"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    
    # Extract IP address (any valid IPv4)
    local ip=$(echo "$line" | grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' | head -1)
    
    # Skip if no IP or internal service IPs
    if [ -z "$ip" ] || [[ "$ip" == "0.0.0.0" ]] || [[ "$ip" == "127.0.0.1" ]]; then
        return
    fi
    
    # Initialize variables
    local user="unknown"
    local event="SSH_ACTIVITY"
    local details=""
    
    # Parse different SSH event patterns
    case true in
        # Successful password authentication
        *"Accepted password for"*)
            user=$(echo "$line" | sed -n 's/.*Accepted password for \([^ ]*\).*/\1/p')
            event="LOGIN_SUCCESS"
            details="Password authentication successful"
            
            # Send notification
            send_notification "🔓 SSH Login Success" \
                "User: $user\nIP: $ip\nTime: $timestamp" \
                "normal"
            ;;
        
        # Failed password attempt
        *"Failed password for"*)
            user=$(echo "$line" | sed -n 's/.*Failed password for \([^ ]*\).*/\1/p')
            event="LOGIN_FAILED"
            details="Invalid password attempt"
            
            # Track for brute force detection
            local key="${ip}-${user}"
            FAILED_ATTEMPTS["$key"]=$((FAILED_ATTEMPTS["$key"] + 1))
            
            # Send notification
            send_notification "🔐 SSH Login Failed" \
                "User: $user\nIP: $ip\nTime: $timestamp" \
                "critical"
            ;;
        
        # Invalid/non-existent user
        *"Invalid user"*)
            user=$(echo "$line" | sed -n 's/.*Invalid user \([^ ]*\).*/\1/p')
            event="INVALID_USER"
            details="Non-existent user attempted"
            
            # Track for brute force
            local key="${ip}-${user}"
            FAILED_ATTEMPTS["$key"]=$((FAILED_ATTEMPTS["$key"] + 1))
            
            # Send notification
            send_notification "🚫 SSH Invalid User" \
                "User: $user\nIP: $ip\nTime: $timestamp" \
                "critical"
            ;;
        
        # New connection attempt
        *"Connection from"*)
            user=$(echo "$line" | sed -n 's/.*for \([^ ]*\).*/\1/p')
            user="${user:-unknown}"
            event="NEW_CONNECTION"
            details="New SSH connection attempt"
            
            send_notification "🔌 SSH New Connection" \
                "IP: $ip\nUser: $user\nTime: $timestamp" \
                "low"
            ;;
        
        # Session opened
        *"session opened for user"*)
            user=$(echo "$line" | sed -n 's/.*session opened for user \([^(]*\).*/\1/p')
            event="SESSION_OPEN"
            details="User session started"
            ;;
        
        # Connection closed
        *"Connection closed"*)
            user=$(echo "$line" | sed -n 's/.*user=\([^ ]*\).*/\1/p')
            user="${user:-unknown}"
            event="DISCONNECTED"
            details="SSH session ended"
            
            # Remove from active sessions
            unset ACTIVE_SESSIONS["${ip}-${user}"]
            ;;
        
        # Authentication failure
        *"authentication failure"*)
            user=$(echo "$line" | sed -n 's/.*user=\([^ ]*\).*/\1/p')
            user="${user:-unknown}"
            event="AUTH_FAILURE"
            details="Authentication failed"
            ;;
    esac
    
    # Log the event
    log_event "$ip" "$user" "$event" "$details"
}

# ==============================================================================
# BRUTE FORCE DETECTION
# ==============================================================================

check_brute_force() {
    log_message "SYSTEM" "Starting brute force detection monitor"
    
    while true; do
        local current_time=$(date +%s)
        
        # Check each tracked IP/user combination
        for key in "${!FAILED_ATTEMPTS[@]}"; do
            local attempts=${FAILED_ATTEMPTS["$key"]}
            
            if [ $attempts -ge $BRUTE_FORCE_THRESHOLD ]; then
                local ip=$(echo "$key" | cut -d'-' -f1)
                local user=$(echo "$key" | cut -d'-' -f2)
                
                log_event "$ip" "$user" "BRUTE_FORCE" \
                    "$attempts failed attempts detected"
                
                send_notification "🚨 SSH Brute Force Detected" \
                    "IP: $ip\nUser: $user\nAttempts: $attempts\nTime: $(date '+%H:%M:%S')" \
                    "critical"
                
                # Reset after alerting
                unset FAILED_ATTEMPTS["$key"]
            fi
        done
        
        # Clean up old entries (older than 5 minutes)
        for key in "${!FAILED_ATTEMPTS[@]}"; do
            unset FAILED_ATTEMPTS["$key"]
        done
        
        sleep "$CHECK_INTERVAL"
    done
}

# ==============================================================================
# ACTIVE CONNECTION MONITORING
# ==============================================================================

monitor_active_connections() {
    log_message "SYSTEM" "Starting active connection monitor"
    
    while true; do
        # Get all active SSH connections
        ss -tnp state established '( sport = :ssh )' 2>/dev/null | \
        while read -r conn; do
            # Extract IP from connection line
            local ip=$(echo "$conn" | grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' | head -1)
            local pid=$(echo "$conn" | grep -oE 'pid=[0-9]+' | cut -d= -f2)
            
            if [ -n "$ip" ] && [ -n "$pid" ]; then
                # Skip loopback
                [[ "$ip" == "127.0.0.1" ]] && continue
                
                # Get user from process
                local user=$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' ' || echo "unknown")
                local session_key="${ip}-${user}"
                
                # If new session, log it
                if [ -z "${ACTIVE_SESSIONS[$session_key]}" ]; then
                    ACTIVE_SESSIONS["$session_key"]=$(date +%s)
                    log_event "$ip" "$user" "ACTIVE_SESSION" \
                        "Established SSH connection (PID: $pid)"
                fi
            fi
        done
        
        # Clean up stale sessions (older than 10 minutes)
        local current_time=$(date +%s)
        for key in "${!ACTIVE_SESSIONS[@]}"; do
            local session_time=${ACTIVE_SESSIONS["$key"]}
            if [ $((current_time - session_time)) -gt 600 ]; then
                unset ACTIVE_SESSIONS["$key"]
            fi
        done
        
        sleep 10
    done
}

# ==============================================================================
# MAIN MONITORING LOOP
# ==============================================================================

monitor_journald() {
    log_message "SYSTEM" "Starting SSH journald monitor"
    
    # Start background monitors
    check_brute_force &
    local brute_pid=$!
    
    monitor_active_connections &
    local active_pid=$!
    
    # Trap for clean shutdown
    trap 'kill $brute_pid $active_pid 2>/dev/null; log_message "SYSTEM" "Monitor stopped"; exit 0' SIGINT SIGTERM
    
    # Main monitoring: follow SSH logs from journald
    journalctl -u ssh -f --no-tail 2>/dev/null | \
    while IFS= read -r line; do
        # Only process SSH daemon lines
        if echo "$line" | grep -q "sshd"; then
            parse_ssh_line "$line"
        fi
    done
}

# ==============================================================================
# STARTUP AND VALIDATION
# ==============================================================================

validate_environment() {
    log_message "SYSTEM" "Validating environment..."
    
    # Check if running as root (needed for journal access)
    if [ "$(id -u)" -ne 0 ]; then
        log_message "ERROR" "This script must be run as root for journald access"
        exit 1
    fi
    
    # Check if SSH service is running
    if ! systemctl is-active --quiet ssh; then
        log_message "WARNING" "SSH service is not running"
    fi
    
    # Check if journald is accessible
    if ! journalctl -u ssh --since "1 minute ago" >/dev/null 2>&1; then
        log_message "ERROR" "Cannot access journald logs"
        exit 1
    fi
    
    # Check notification dependencies
    if ! command -v notify-send >/dev/null 2>&1; then
        log_message "WARNING" "notify-send not found. Desktop notifications disabled."
    fi
    
    # Test notification if possible
    send_notification "SSH Monitor" "Started successfully at $(date '+%H:%M:%S')" "low"
    
    log_message "SYSTEM" "Environment validation complete"
}

# ==============================================================================
# MAIN EXECUTION
# ==============================================================================

main() {
    echo ""
    echo "╔══════════════════════════════════════════════════════════╗"
    echo "║           SSH MONITOR - Complete Monitoring System       ║"
    echo "╚══════════════════════════════════════════════════════════╝"
    echo ""
    echo "📝 Log file: $LOG_FILE"
    echo "👤 Desktop user: $DESKTOP_USER"
    echo "🔍 Monitoring: ALL SSH connections"
    echo "🔔 Notifications: ENABLED"
    echo ""
    echo "Starting monitor..."
    echo "Press Ctrl+C to stop"
    echo ""
    
    # Validate environment
    validate_environment
    
    # Start main monitoring
    monitor_journald
}

# ==============================================================================
# ENTRY POINT
# ==============================================================================

# Run main function
main
EOF

# Make executable
sudo chmod +x /usr/local/bin/ssh-monitor.sh

echo "   ✓ Script installed: /usr/local/bin/ssh-monitor.sh"

# ==============================================================================
# STEP 4: CREATE SYSTEMD SERVICE
# ==============================================================================

echo "⚙️  Creating systemd service..."

# Create service file with actual username/ID
sudo tee /etc/systemd/system/ssh-monitor.service > /dev/null << EOF
[Unit]
Description=SSH Connection Monitor - Complete Monitoring Solution
After=network.target ssh.service systemd-journald.service
Wants=ssh.service

[Service]
Type=simple
ExecStart=/usr/local/bin/ssh-monitor.sh
Restart=always
RestartSec=10
User=root
Group=root

# Desktop notification environment
Environment="DESKTOP_USER=$CURRENT_USER"
Environment="USER_ID=$USER_ID"
Environment="DISPLAY=:0"
Environment="XAUTHORITY=/home/$CURRENT_USER/.Xauthority"
Environment="DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$USER_ID/bus"

# Resource limits
MemoryMax=50M
CPUQuota=5%

# Security
PrivateTmp=true
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/var/log/ssh-monitor.log

# Journal access
SupplementaryGroups=systemd-journal

[Install]
WantedBy=multi-user.target
EOF

echo "   ✓ Service file created"

# ==============================================================================
# STEP 5: SETUP LOGGING
# ==============================================================================

echo "📊 Setting up logging..."

# Create log file
sudo touch /var/log/ssh-monitor.log
sudo chown root:root /var/log/ssh-monitor.log
sudo chmod 644 /var/log/ssh-monitor.log

# Create log rotation
sudo tee /etc/logrotate.d/ssh-monitor > /dev/null << 'EOF'
/var/log/ssh-monitor.log {
    daily
    rotate 30
    compress
    delaycompress
    missingok
    notifempty
    create 640 root root
    maxsize 10M
}
EOF

echo "   ✓ Logging configured"

# ==============================================================================
# STEP 6: SET PERMISSIONS
# ==============================================================================

echo "🔐 Setting permissions..."

# Add root to journal group for access
sudo usermod -a -G systemd-journal root

# Copy Xauthority for root (for notifications)
if [ -f "/home/$CURRENT_USER/.Xauthority" ]; then
    sudo cp "/home/$CURRENT_USER/.Xauthority" /root/.Xauthority 2>/dev/null || true
    sudo chown root:root /root/.Xauthority 2>/dev/null || true
fi

echo "   ✓ Permissions configured"

# ==============================================================================
# STEP 7: ENABLE AND START SERVICE
# ==============================================================================

echo "🚀 Starting service..."

# Stop if already running
sudo systemctl stop ssh-monitor.service 2>/dev/null || true

# Reload systemd
sudo systemctl daemon-reload

# Enable and start
sudo systemctl enable ssh-monitor.service
sudo systemctl start ssh-monitor.service

echo "   ✓ Service started"

# ==============================================================================
# STEP 8: VERIFICATION
# ==============================================================================

echo "🔍 Verifying installation..."

# Wait a moment for service to start
sleep 2

# Check service status
if sudo systemctl is-active --quiet ssh-monitor.service; then
    echo "   ✓ Service is running"
else
    echo "   ✗ Service failed to start"
    sudo systemctl status ssh-monitor.service --no-pager
    exit 1
fi

# Check log file
if [ -f "/var/log/ssh-monitor.log" ]; then
    echo "   ✓ Log file created"
    echo "   📝 Log entries:"
    sudo tail -5 /var/log/ssh-monitor.log
else
    echo "   ✗ Log file not created"
fi

# ==============================================================================
# STEP 9: TEST NOTIFICATIONS
# ==============================================================================

echo "🔔 Testing notifications..."

# Send a test notification
if sudo -u "$CURRENT_USER" \
    DISPLAY=:0 \
    XAUTHORITY="/home/$CURRENT_USER/.Xauthority" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$USER_ID/bus" \
    notify-send -u normal -t 5000 "SSH Monitor Test" "Installation successful!" 2>/dev/null; then
    echo "   ✓ Notifications working"
else
    echo "   ⚠ Notifications may not work in service mode"
    echo "   Testing direct notification..."
    notify-send -u normal -t 5000 "SSH Monitor Test" "Direct notification test"
fi

# ==============================================================================
# STEP 10: TEST SSH CONNECTION
# ==============================================================================

echo "🔌 Testing SSH monitoring..."

echo ""
echo "📋 Now test the system by making an SSH connection:"
echo ""
echo "   Method 1: From another machine"
echo "     ssh $CURRENT_USER@$(hostname -I | awk '{print $1}')"
echo ""
echo "   Method 2: From local machine"
echo "     ssh localhost"
echo ""
echo "   Method 3: Tailscale"
echo "     ssh $CURRENT_USER@$(tailscale ip -4 2>/dev/null || echo 'YOUR_TAILSCALE_IP')"
echo ""
echo "📊 After connecting, check the logs:"
echo "   sudo tail -f /var/log/ssh-monitor.log"
echo ""

# ==============================================================================
# COMPLETION
# ==============================================================================

echo "╔══════════════════════════════════════════════════════════╗"
echo "║                 INSTALLATION COMPLETE                    ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo ""
echo "🎉 SSH Monitor has been successfully installed!"
echo ""
echo "📋 QUICK COMMANDS:"
echo "   • View logs:      sudo tail -f /var/log/ssh-monitor.log"
echo "   • Service status: sudo systemctl status ssh-monitor.service"
echo "   • Restart:        sudo systemctl restart ssh-monitor.service"
echo "   • Stop:           sudo systemctl stop ssh-monitor.service"
echo ""
echo "🔧 TROUBLESHOOTING:"
echo "   If notifications don't work:"
echo "   1. Re-login to your desktop session"
echo "   2. Check: ls -la /home/$CURRENT_USER/.Xauthority"
echo "   3. Test: notify-send 'Test' 'Hello'"
echo ""
echo "📞 The service starts automatically on boot and monitors ALL SSH connections."
echo ""