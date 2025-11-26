#!/bin/bash
# Script to extract all package names from a connected Android device
# Can be run with or without root access
# Provides options to filter system apps, user apps, or show all

# Colors for better output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Function to print colored output
print_colored() {
    local color=$1
    local message=$2
    echo -e "${color}${message}${NC}"
}

# Function to check if device is connected and authorized
check_device() {
    if ! adb devices | grep -q "device$"; then
        print_colored $RED "No authorized devices found or device not connected."
        print_colored $YELLOW "Please check your connection and authorize ADB debugging on your device."
        exit 1
    fi
}

# Function to check root access
check_root() {
    if adb shell "su -c 'id'" 2>/dev/null | grep -q "uid=0"; then
        print_colored $GREEN "Root access available."
        return 0
    else
        print_colored $YELLOW "Root access not available. Some features may be limited."
        return 1
    fi
}

# Function to get all packages
get_all_packages() {
    print_colored $BLUE "Extracting all packages..."
    adb shell pm list packages | sed 's/package://' | sort
}

# Function to get only user-installed packages
get_user_packages() {
    print_colored $BLUE "Extracting user-installed packages..."
    adb shell pm list packages -3 | sed 's/package://' | sort
}

# Function to get only system packages
get_system_packages() {
    print_colored $BLUE "Extracting system packages..."
    adb shell pm list packages -s | sed 's/package://' | sort
}

# Function to get enabled packages only
get_enabled_packages() {
    print_colored $BLUE "Extracting enabled packages..."
    adb shell pm list packages -e | sed 's/package://' | sort
}

# Function to get disabled packages only
get_disabled_packages() {
    print_colored $BLUE "Extracting disabled packages..."
    adb shell pm list packages -d | sed 's/package://' | sort
}

# Function to get packages with their app names (requires more processing)
get_packages_with_names() {
    local filter_type=$1
    print_colored $BLUE "Extracting packages with app names (this may take a while)..."
    
    local packages
    case $filter_type in
        "user")
            packages=$(adb shell pm list packages -3 | sed 's/package://')
            ;;
        "system")
            packages=$(adb shell pm list packages -s | sed 's/package://')
            ;;
        "enabled")
            packages=$(adb shell pm list packages -e | sed 's/package://')
            ;;
        "disabled")
            packages=$(adb shell pm list packages -d | sed 's/package://')
            ;;
        *)
            packages=$(adb shell pm list packages | sed 's/package://')
            ;;
    esac
    
    echo "Package Name | App Label"
    echo "----------------------------------------"
    
    for package in $packages; do
        # Get the app label/name
        app_name=$(adb shell dumpsys package "$package" 2>/dev/null | grep -A1 "applicationInfo" | grep -o "name=[^,]*" | head -1 | cut -d= -f2 2>/dev/null)
        
        # If app_name is empty, try to get it from pm dump
        if [ -z "$app_name" ] || [ "$app_name" = "$package" ]; then
            app_name=$(adb shell pm dump "$package" 2>/dev/null | grep "applicationInfo" | grep -o "name=[^ ]*" | cut -d= -f2 2>/dev/null)
        fi
        
        # If still empty, try to get label from dumpsys
        if [ -z "$app_name" ] || [ "$app_name" = "$package" ]; then
            app_name=$(adb shell dumpsys package "$package" 2>/dev/null | grep -i "label" | head -1 | sed 's/.*=//' | sed 's/[[:space:]]*$//' 2>/dev/null)
        fi
        
        # If still empty, use package name
        if [ -z "$app_name" ]; then
            app_name="Unknown"
        fi
        
        echo "$package | $app_name"
    done | sort
}

# Function to get packages with data directories (requires root)
get_packages_with_data() {
    local has_root=$1
    if [ $has_root -eq 0 ]; then
        print_colored $BLUE "Extracting packages with data directories..."
        echo "Package Name | Data Directory Exists"
        echo "----------------------------------------"
        
        for package in $(adb shell pm list packages | sed 's/package://'); do
            data_exists=$(adb shell su -c "[ -d /data/data/$package ] && echo 'YES' || echo 'NO'" 2>/dev/null)
            echo "$package | $data_exists"
        done | sort
    else
        print_colored $RED "Root access required for this option."
        return 1
    fi
}

# Function to save output to file
save_to_file() {
    local output_file=$1
    local content=$2
    echo "$content" > "$output_file"
    print_colored $GREEN "Output saved to: $output_file"
}

# Function to print usage
print_usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "OPTIONS:"
    echo "  -a, --all           Extract all packages (default)"
    echo "  -u, --user          Extract only user-installed packages"
    echo "  -s, --system        Extract only system packages"
    echo "  -e, --enabled       Extract only enabled packages"
    echo "  -d, --disabled      Extract only disabled packages"
    echo "  -n, --with-names    Extract packages with app names (slower)"
    echo "  -r, --with-data     Extract packages with data directory info (requires root)"
    echo "  -o, --output FILE   Save output to specified file"
    echo "  -h, --help          Show this help message"
    echo ""
    echo "Examples:"
    echo "  $0 -u -o user_apps.txt          # Save user apps to file"
    echo "  $0 -n -u                        # Show user apps with names"
    echo "  $0 -r                           # Show all apps with data directory info"
}

# Main script starts here
print_colored $BLUE "========================================================="
print_colored $BLUE "Android Package Name Extractor"
print_colored $BLUE "========================================================="

# Kill and restart ADB server
print_colored $YELLOW "Restarting ADB server..."
adb kill-server
sudo adb start-server

# Check device connection
check_device

# Check root access
HAS_ROOT=1
if check_root; then
    HAS_ROOT=0
    # Try to restart ADB as root
    adb root 2>/dev/null
fi

# Default values
EXTRACT_TYPE="all"
WITH_NAMES=false
WITH_DATA=false
OUTPUT_FILE=""

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        -a|--all)
            EXTRACT_TYPE="all"
            shift
            ;;
        -u|--user)
            EXTRACT_TYPE="user"
            shift
            ;;
        -s|--system)
            EXTRACT_TYPE="system"
            shift
            ;;
        -e|--enabled)
            EXTRACT_TYPE="enabled"
            shift
            ;;
        -d|--disabled)
            EXTRACT_TYPE="disabled"
            shift
            ;;
        -n|--with-names)
            WITH_NAMES=true
            shift
            ;;
        -r|--with-data)
            WITH_DATA=true
            shift
            ;;
        -o|--output)
            OUTPUT_FILE="$2"
            shift 2
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        *)
            print_colored $RED "Unknown option: $1"
            print_usage
            exit 1
            ;;
    esac
done

# Execute based on options
if [ "$WITH_DATA" = true ]; then
    output=$(get_packages_with_data $HAS_ROOT)
elif [ "$WITH_NAMES" = true ]; then
    output=$(get_packages_with_names "$EXTRACT_TYPE")
else
    case $EXTRACT_TYPE in
        "user")
            output=$(get_user_packages)
            ;;
        "system")
            output=$(get_system_packages)
            ;;
        "enabled")
            output=$(get_enabled_packages)
            ;;
        "disabled")
            output=$(get_disabled_packages)
            ;;
        *)
            output=$(get_all_packages)
            ;;
    esac
fi

# Display output
echo ""
echo "$output"

# Save to file if specified
if [ -n "$OUTPUT_FILE" ]; then
    save_to_file "$OUTPUT_FILE" "$output"
fi

# Show summary
package_count=$(echo "$output" | grep -v "^Package Name\|^---\|^$" | wc -l)
print_colored $GREEN ""
print_colored $GREEN "========================================================="
print_colored $GREEN "Extraction completed. Total packages found: $package_count"
print_colored $GREEN "========================================================="
