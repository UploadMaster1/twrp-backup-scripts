#!/bin/bash
# Modified script to restore apps from a TWRP backup to a rooted Android phone
# Now accepts specific app packages as arguments or runs on all packages if none provided

# Local paths where the backup was extracted
localpackages="data/data/"
localapkpath="data/app"  # Path to app directory

# Android delivery destination for app data
remotepackages='/data/data/'

# Temporary directory on the phone - changed to a more accessible location
phone_temp_dir="/sdcard/restore_temp"

# Function to check if device is connected and authorized
check_device() {
    if ! adb devices | grep -q "device$"; then
        echo "No authorized devices found or device not connected."
        echo "Please check your connection and authorize ADB debugging on your device."
        exit 1
    fi
}

# Function to find the APK directory for a package
find_apk_dir() {
    local package="$1"
    local apk_dir

    # Search for base.apk in directories that might contain the package name
    apk_dir=$(find "$localapkpath" -type d -path "*/*$package*" | head -n 1)

    if [ -z "$apk_dir" ]; then
        # Try a more flexible search if the exact match failed
        apk_dir=$(find "$localapkpath" -type d | grep -i "$package" | head -n 1)
    fi

    echo "$apk_dir"
}

# Function to install an app with all its split APKs
install_app() {
    local apk_dir="$1"
    local tmp_apk_list="/tmp/apk_list_$$.txt"

    # Check if directory exists
    if [ ! -d "$apk_dir" ]; then
        echo "APK directory not found: $apk_dir"
        return 1
    fi

    # Find base.apk and all split APKs
    find "$apk_dir" -name "*.apk" > "$tmp_apk_list"

    if [ ! -s "$tmp_apk_list" ]; then
        echo "No APKs found in $apk_dir"
        rm -f "$tmp_apk_list"
        return 1
    fi

    # Ask for confirmation to install
    read -p "Do you want to install this app? (y/n): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Skipping installation for $package"
        rm -f "$tmp_apk_list"
        return 1
    fi

    # Install all APKs at once using the -t flag to allow test packages
    echo "Installing APKs from $apk_dir..."
    echo "This may take a while, please wait..."
    adb install-multiple -r -t $(cat "$tmp_apk_list")
    local install_result=$?

    if [ $install_result -eq 0 ]; then
        echo "Installation completed successfully."
    else
        echo "Installation failed with error code $install_result."
    fi

    rm -f "$tmp_apk_list"
    return $install_result
}

# Function to get user IDs for an app
get_app_user_ids() {
    local package="$1"
    # We'll still determine the user number for informational purposes
    # but won't use it directly in commands that might cause parsing issues
    USER_NUMBER=$(adb shell "pm list users" | grep -oE "UserInfo{[0-9]+" | grep -oE "[0-9]+" | head -1)

    # Get the user and group IDs
    userid=$(adb shell su -c "stat -c '%U' $remotepackages$package 2>/dev/null || echo 'unknown'")
    groupid=$(adb shell su -c "stat -c '%G' $remotepackages$package 2>/dev/null || echo 'unknown'")

    # Get cache user and group IDs if they exist
    cacheuserid=$userid
    cachegroupid=$groupid

    if [ "$userid" = "unknown" ]; then
        # If we couldn't get the IDs, use the package UID
        uid=$(adb shell "dumpsys package $package | grep userId | head -n1 | sed 's/.*userId=//' | sed 's/ .*//'")
        if [ ! -z "$uid" ]; then
            userid=$uid
            groupid=$uid
            cacheuserid=$uid
            cachegroupid=$uid
        else
            userid=10000
            groupid=10000
            cacheuserid=10000
            cachegroupid=10000
        fi
    fi
}

# Function to setup proper temp directory with permissions
setup_temp_directory() {
    echo "Setting up temporary directory with proper permissions..."
    
    # Create temp directory on sdcard (more accessible)
    adb shell "mkdir -p $phone_temp_dir"
    
    # Verify directory was created
    if ! adb shell "test -d $phone_temp_dir"; then
        echo "Failed to create temp directory on device"
        return 1
    fi
    
    echo "Temp directory created successfully at $phone_temp_dir"
    return 0
}

# Function to check for tar binary on device and find the correct path
check_tar_binary() {
    echo "Checking for tar binary on device..."
    
    # Check common locations for tar
    local tar_locations=(
        "/data/local/tmp/tar"
    )
    
    for tar_path in "${tar_locations[@]}"; do
        if adb shell su -c "test -x '$tar_path'" 2>/dev/null; then
            echo "Found tar at: $tar_path"
            TAR_BINARY="$tar_path"
            return 0
        fi
    done
    
    # If no tar found, try to use busybox tar
    if adb shell su -c "busybox tar --help" >/dev/null 2>&1; then
        echo "Using busybox tar"
        TAR_BINARY="busybox tar"
        return 0
    fi
    
    echo "ERROR: No tar binary found on device"
    echo "Please ensure tar is available on your device or copy a tar binary to /data/local/tmp/"
    return 1
}

# Fixed push_data_efficient function
push_data_efficient() {
    local package="$1"
    local source="${localpackages}${package}"

    echo "Pushing data for $package using efficient compressed method..."

    # Check if source exists and has files - FIXED with sudo
    if [ ! -d "$source" ] || [ -z "$(sudo ls -A "$source" 2>/dev/null)" ]; then
        echo "No data to restore for $package"
        return 0
    fi

    # Ask for confirmation to restore data
    read -p "Do you want to restore data for this app? (y/n): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Skipping data restoration for $package"
        return 0
    fi

    # Stop the app and clear its data
    echo "Stopping app and clearing data..."
    adb shell su -c "am force-stop $package"
    adb shell su -c "pm clear $package || true"

    # Remove cache directories to reduce size - FIXED with sudo
    echo "Removing cache directories..."
    sudo rm -rf "$source/cache" 2>/dev/null || true
    sudo rm -rf "$source/code_cache" 2>/dev/null || true

    # Create compressed archive - FIXED with sudo and proper permissions
    echo "Creating compressed archive..."
    local archive_name="restore_${package}.tar.gz"
    
    # Create archive using the working method from manual process
    sudo tar czf "$archive_name" -C "$localpackages" "$package/"
    
    # Push archive to phone
    echo "Copying archive to phone..."
    if ! adb push "$archive_name" "$phone_temp_dir/$archive_name"; then
        echo "Failed to push archive to device"
        rm -f "$archive_name"
        return 1
    fi
    
    # Clean up local archive
    rm -f "$archive_name"

    # Extract archive on phone using a simplified and more reliable command
    echo "Extracting archive on phone..."
    
    # THE FIX IS HERE: This command tells tar to extract the archive file into the target directory.
    # It avoids the complex "cd && tar" which was causing the read-only error.
    if ! adb shell su -c "'$TAR_BINARY' -xzf '$phone_temp_dir/$archive_name' -C '$remotepackages'"; then
        echo "Failed to extract archive"
        adb shell su -c "rm -f '$phone_temp_dir/$archive_name'"
        return 1
    fi
    
    # Get the app UID (like manual process)
    echo "Getting app UID and setting permissions..."
    local app_uid=$(adb shell "dumpsys package $package | grep userId | head -n1 | sed 's/.*userId=//' | sed 's/ .*//'")
    
    if [ -z "$app_uid" ]; then
        echo "Warning: Could not get app UID, using default"
        app_uid="10000"
    fi
    
    # Set correct ownership (like manual process)
    adb shell su -c "chown -R $app_uid:$app_uid '$remotepackages$package'"
    
    # Restore SELinux context (like manual process)
    adb shell su -c "restorecon -R '$remotepackages$package'"
    
    # Clean up temporary file on phone
    adb shell su -c "rm -f '$phone_temp_dir/$archive_name'"
    
    echo "Data restoration completed for $package"
}

# Function to restore a single package with confirmation
restore_pkg() {
    local package="$1"
    if [ -z "$package" ]; then
        return
    fi

    echo "========================================================="
    echo "Package: $package"

    # Check if package exists in backup
    if [ ! -d "$localpackages$package" ]; then
        echo "Package $package not found in backup. Skipping."
        return
    fi

    # Skip known system folders that shouldn't be restored
    if [[ "$package" == "android" || "$package" == "com.android.systemui" || "$package" == "system" ]]; then
        echo "Skipping system package: $package (restoring might cause issues)"
        return
    fi

    # Ask for confirmation
    read -p "Do you want to restore this app? (y/n): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Skipping $package"
        return
    fi

    # Check if the package is installed
    if adb shell pm list packages | grep -q "package:$package"; then
        echo "Package $package is already installed. Restoring data only."
    else
        echo "Package $package is not installed. Installing APK."

        # Find the APK directory
        local apk_dir=$(find_apk_dir "$package")

        if [ -n "$apk_dir" ]; then
            echo "Found APK directory: $apk_dir"

            # Install the app with all its split APKs
            if ! install_app "$apk_dir"; then
                echo "Failed to install APK for $package. Skipping restoration for this package."
                return
            fi
        else
            echo "APK directory for package $package not found. Skipping installation."
            return
        fi
    fi

    # Push data using efficient method
    echo "Restoring app data..."
    echo "This may take a while depending on the amount of data, please wait..."
    push_data_efficient "$package"

    echo "Package $package restored on device."

    # Inform user that the app has been restored
    echo "----------------------------------------"
    echo "✓ $package has been fully restored."
    echo "----------------------------------------"
}

# Function to verify root access
check_root() {
    echo "Checking root access..."
    if ! adb shell "su -c 'id'" | grep -q "uid=0"; then
        echo "ERROR: Root access not available on device."
        echo "This script requires root access to restore app data properly."
        exit 1
    fi
    echo "Root access confirmed."
}

# Function to check if a package is in the backup
is_package_in_backup() {
    local package="$1"
    if [ -d "$localpackages$package" ]; then
        return 0
    else
        return 1
    fi
}

# Function to print usage information
print_usage() {
    echo "Usage: $0 [package1] [package2] ..."
    echo "  If no packages are specified, all packages in the backup will be processed."
    echo "  To restore specific packages, provide their names as arguments."
    echo "  Example: $0 com.example.app1 com.example.app2"
}

# Main script starts here
echo "========================================================="
echo "Android App Restore Script (TWRP Backup) - ROOT VERSION"
echo "========================================================="
echo "This script will restore apps from a TWRP backup."
echo "You will be prompted to confirm each app installation and data restoration."
echo "Please keep your device connected and unlocked during the process."
echo "========================================================="

# Kill existing ADB server
echo "Killing ADB server"
adb kill-server

# Start ADB server with sudo
echo "Starting ADB server with sudo"
sudo adb start-server

# Check if device is connected and authorized
check_device

# Try to restart ADB as root
echo "Starting ADB as root"
adb root

# Verify we have proper root access
check_root

# Check for tar binary on device
if ! check_tar_binary; then
    exit 1
fi

# Setup temporary directory on the phone
if ! setup_temp_directory; then
    echo "Failed to setup temporary directory. Exiting."
    exit 1
fi

# Check if specific packages were provided as arguments
if [ $# -gt 0 ]; then
    # Use the specified packages
    packages=""
    for pkg in "$@"; do
        if is_package_in_backup "$pkg"; then
            packages="$packages $pkg"
        else
            echo "Warning: Package $pkg not found in backup. Skipping."
        fi
    done
    
    # If no valid packages were found, exit
    if [ -z "$packages" ]; then
        echo "Error: No valid packages found in the backup. Exiting."
        exit 1
    fi
else
    # No arguments provided, use all packages in the backup
    echo "No specific packages provided. Generating package list from $localpackages..."
    packages=$(ls -1 "$localpackages")
fi

# Count packages for progress tracking
total_packages=$(echo "$packages" | wc -w)
current=0

# Process each package
echo "Starting restoration process..."
echo "You will be prompted for each app."
echo "----------------------------------------"

for package in $packages; do
    current=$((current + 1))
    echo "[$current/$total_packages] Processing..."
    echo "App: $package"

    # Provide a bit more information about the app
    app_name=$(adb shell "dumpsys package $package | grep 'applicationInfo' | grep -o 'name=[^ ]*' | cut -d= -f2" 2>/dev/null || echo "Unknown")
    echo "App name: $app_name"

    restore_pkg "$package"
    echo "----------------------------------------"
    sleep 1  # slight pause between packages
done

# Clean up temporary directory
echo "Cleaning up temporary directory on phone..."
adb shell "rm -rf $phone_temp_dir"

echo "========================================================="
echo "Restoration process completed."
echo "========================================================="