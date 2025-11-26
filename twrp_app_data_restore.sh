#!/bin/bash
# MODIFIED script to restore apps from a TWRP backup to a rooted Android phone
# Now uses coordinated restoration to prevent data interference
# MODIFICATION: Does not default to UID 10000; prints a summary of apps that failed UID detection.

# Local paths where the backup was extracted
localpackages="data/data/"
localapkpath="data/app"  # Path to app directory
localandroidpath="data/abc/0/Android"  # Path to Android data directory

# Android delivery destination for app data
remotepackages='/data/data/'
remoteandroidpath='/data/media/0/Android'  # Path to Android data on device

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

# Function to setup proper temp directory with permissions
setup_temp_directory() {
    echo "Setting up temporary directory with proper permissions..."
    
    # Create temp directory on sdcard (more accessible)
    adb shell su -c "mkdir -p $phone_temp_dir"
    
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

# COORDINATED RESTORATION FUNCTION - This prevents data interference
restore_pkg_coordinated() {
    local package="$1"
    if [ -z "$package" ]; then
        return 1
    fi

    echo "========================================================="
    echo "Package: $package (COORDINATED RESTORATION)"

    # Check if package exists in backup
    if [ ! -d "$localpackages$package" ]; then
        echo "Package $package not found in backup. Skipping."
        return 1
    fi

    # Skip known system folders that shouldn't be restored
    if [[ "$package" == "android" || "$package" == "com.android.systemui" || "$package" == "system" ]]; then
        echo "Skipping system package: $package (restoring might cause issues)"
        return 1
    fi

    # Ask for confirmation ONCE for the entire package
    read -p "Do you want to restore this app (including all data)? (y/n): " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Skipping $package"
        return 1
    fi

    # STEP 1: Install APK if needed
    if adb shell pm list packages | grep -q "package:$package"; then
        echo "Package $package is already installed."
    else
        echo "Package $package is not installed. Installing APK."
        local apk_dir=$(find_apk_dir "$package")
        if [ -n "$apk_dir" ]; then
            echo "Found APK directory: $apk_dir"
            read -p "Do you want to install this app? (y/n): " -n 1 -r
            echo
            if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                echo "Skipping installation for $package"
                return 1
            fi
            if ! install_app "$apk_dir"; then
                echo "Failed to install APK for $package. Skipping restoration for this package."
                return 1
            fi
        else
            echo "APK directory for package $package not found. Skipping installation."
            return 1
        fi
    fi

    # STEP 2: Get app UID while app is installed and running (BEFORE stopping it)
    echo "Getting app UID and user info..."
    
    # Try multiple methods to get the UID
    local app_uid=""
    local app_gid=""
    
    # Method 1: From dumpsys package
    app_uid=$(adb shell "dumpsys package $package 2>/dev/null | grep -E 'userId=|appId=' | head -n1 | sed 's/.*userId=//' | sed 's/.*appId=//' | sed 's/ .*//' | tr -d '\r\n'")
    
    # Method 2: From ps output (if app is running)
    if [ -z "$app_uid" ]; then
        app_uid=$(adb shell "ps | grep $package | head -n1 | awk '{print \$2}' | tr -d '\r\n'")
        if [ -n "$app_uid" ]; then
            # Convert PID to UID using stat on /proc/PID
            app_uid=$(adb shell "stat -c %u /proc/$app_uid 2>/dev/null | tr -d '\r\n'")
        fi
    fi
    
    # Method 3: From existing /data/data directory ownership
    if [ -z "$app_uid" ]; then
        app_uid=$(adb shell su -c "stat -c %U /data/data/$package 2>/dev/null | tr -d '\r\n'")
    fi
    
    # Method 4: Parse from package manager list with UID
    if [ -z "$app_uid" ]; then
        app_uid=$(adb shell "pm list packages -U | grep $package | sed 's/.*uid://' | tr -d '\r\n'")
    fi
    
    # If still no UID found, calculate it from package info
    if [ -z "$app_uid" ] || [ "$app_uid" = "unknown" ]; then
        echo "Trying alternative UID detection methods..."
        
        # Get the app's assigned user ID from package manager
        local pkg_info=$(adb shell "dumpsys package $package" 2>/dev/null)
        if [ -n "$pkg_info" ]; then
            app_uid=$(echo "$pkg_info" | grep -E "(userId|appId)" | head -n1 | sed -E 's/.*(userId|appId)=([0-9]+).*/\2/' | tr -d '\r\n')
        fi
        
        # Last resort: if still no UID, we cannot proceed
        if [ -z "$app_uid" ] || [ "$app_uid" = "unknown" ]; then
            echo "ERROR: Could not determine a valid UID for $package. Cannot proceed with restoration."
            echo "Skipping package."
            return 2 # Return specific code for UID failure
        fi
    fi
    
    # Group ID is typically the same as user ID for apps
    app_gid="$app_uid"
    
    # Validate that we got a numeric UID
    if ! [[ "$app_uid" =~ ^[0-9]+$ ]]; then
        echo "ERROR: Invalid non-numeric UID detected ($app_uid). Cannot proceed with restoration."
        echo "Skipping package."
        return 2 # Return specific code for UID failure
    fi
    
    echo "App UID for $package: $app_uid"
    echo "App GID for $package: $app_gid"

    # STEP 3: THOROUGHLY stop the app and keep it stopped
    echo "Stopping app completely and disabling it temporarily..."
    adb shell su -c "am force-stop $package"
    adb shell su -c "killall -9 $package 2>/dev/null || true"
    
    # Disable the app temporarily to prevent auto-restart
    adb shell su -c "pm disable $package 2>/dev/null || true"
    
    # Kill any related processes
    adb shell su -c "ps | grep $package | awk '{print \$2}' | xargs kill -9 2>/dev/null || true"
    
    sleep 3  # Give everything time to die

    echo "App $package is now stopped and disabled"

    # STEP 4: Clear existing data while preserving directory structure
    echo "Clearing existing app data (preserving directory structure)..."
    adb shell su -c "find /data/data/$package -mindepth 1 -delete 2>/dev/null || true"
    
    # Ensure the app data directory exists with correct ownership
    adb shell su -c "mkdir -p /data/data/$package"
    adb shell su -c "chown $app_uid:$app_gid /data/data/$package"

    # STEP 5: Restore /data/data (internal app data) - FIXED VERSION
    if [ -d "$localpackages$package" ] && [ -n "$(sudo ls -A "$localpackages$package" 2>/dev/null)" ]; then
        read -p "Do you want to restore app data? (y/n): " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            echo "Restoring /data/data for $package..."
            
            # Generate unique identifier for this restoration
            local restore_id="restore_${package}_$(date +%s)"
            
            # Check source directory
            if ! sudo test -d "$localpackages$package"; then
                echo "ERROR: Source directory does not exist: $localpackages$package"
                return 1
            fi
            
            local source_size=$(sudo du -sh "$localpackages$package" | cut -f1)
            echo "Source directory size: $source_size"
            
            # Create archive directly from source, excluding cache directories
            local data_archive="data_${package}_$(date +%s).tar.gz"
            echo "Creating archive: $data_archive"
            
            # Create the archive directly from source, excluding cache directories
            if ! sudo tar --preserve-permissions --numeric-owner --xattrs --exclude='cache' --exclude='code_cache' -czf "$data_archive" -C "$localpackages" "$package"; then
                echo "ERROR: Failed to create archive"
                return 1
            fi
            
            # Check if archive was created successfully
            if [ ! -f "$data_archive" ]; then
                echo "ERROR: Archive was not created"
                return 1
            fi
            
            # Verify archive size
            local archive_size=$(stat -c%s "$data_archive" 2>/dev/null || echo "0")
            echo "Archive size: $archive_size bytes"
            
            if [ "$archive_size" -lt 1000 ]; then
                echo "WARNING: Archive seems too small ($archive_size bytes). This might indicate a problem."
                read -p "Continue anyway? (y/n): " -n 1 -r
                echo
                if [[ ! $REPLY =~ ^[Yy]$ ]]; then
                    rm -f "$data_archive"
                    return 1
                fi
            fi
            
            # Push and extract to device
            echo "Pushing archive to device..."
            if ! adb push "$data_archive" "$phone_temp_dir/"; then
                echo "ERROR: Failed to push archive to device"
                rm -f "$data_archive"
                return 1
            fi
            
            echo "Extracting archive directly to app directory..."
            if ! adb shell su -c "'$TAR_BINARY' --preserve-permissions --numeric-owner --xattrs --strip-components=1 -xzf '$phone_temp_dir/$data_archive' -C '/data/data/$package/'"; then
                echo "ERROR: Failed to extract archive directly to app directory"
                rm -f "$data_archive"
                adb shell su -c "rm -f '$phone_temp_dir/$data_archive'"
                return 1
            fi
            
            # Set ownership and permissions with proper syntax
            echo "Setting proper ownership and permissions..."
            adb shell su -c "chown -R $app_uid:$app_uid '/data/data/$package'"
            adb shell su -c "find '/data/data/$package' -type d -exec chmod 755 {} +"
            adb shell su -c "find '/data/data/$package' -type f -exec chmod 644 {} +"
            adb shell su -c "chmod 771 '/data/data/$package/databases' 2>/dev/null || true"
            adb shell su -c "chmod 700 '/data/data/$package/shared_prefs' 2>/dev/null || true"
            
            # Clean up local files
            rm -f "$data_archive"
            adb shell su -c "rm -f '$phone_temp_dir/$data_archive'"
            
            echo "✓ /data/data restored for $package"
        else
            echo "Skipping /data/data restoration for $package"
        fi
    else
        echo "No /data/data to restore for $package"
    fi

    # STEP 6: Restore Android/data, Android/obb, Android/media
    echo "Checking for Android directories..."
    
    local restored_android_data=false
    
    # Check if Android directories exist in backup
    if sudo test -d "$localandroidpath"; then
        # Android/data
        if sudo test -d "$localandroidpath/data/$package" && sudo test -n "$(sudo ls -A "$localandroidpath/data/$package" 2>/dev/null)"; then
            echo "Restoring Android/data for $package..."
            sudo tar --preserve-permissions --xattrs -czpf "android_data_$package.tar.gz" -C "$localandroidpath/data" "$package"
            adb push "android_data_$package.tar.gz" "$phone_temp_dir/"
            adb shell su -c "mkdir -p '$remoteandroidpath/data'"
            adb shell su -c "'$TAR_BINARY' --preserve-permissions --xattrs -xzf '$phone_temp_dir/android_data_$package.tar.gz' -C '$remoteandroidpath/data/'"
            adb shell su -c "chown -R $app_uid:$app_gid '$remoteandroidpath/data/$package'"
            rm -f "android_data_$package.tar.gz"
            adb shell su -c "rm -f '$phone_temp_dir/android_data_$package.tar.gz'"
            echo "✓ Android/data restored for $package"
            restored_android_data=true
        fi

        # Android/obb
        if sudo test -d "$localandroidpath/obb/$package" && sudo test -n "$(sudo ls -A "$localandroidpath/obb/$package" 2>/dev/null)"; then
            echo "Restoring Android/obb for $package..."
            sudo tar --preserve-permissions --xattrs -czpf "android_obb_$package.tar.gz" -C "$localandroidpath/obb" "$package"
            adb push "android_obb_$package.tar.gz" "$phone_temp_dir/"
            adb shell su -c "mkdir -p '$remoteandroidpath/obb'"
            adb shell su -c "'$TAR_BINARY' --preserve-permissions --xattrs -xzf '$phone_temp_dir/android_obb_$package.tar.gz' -C '$remoteandroidpath/obb/'"
            adb shell su -c "chown -R $app_uid:$app_gid '$remoteandroidpath/obb/$package'"
            rm -f "android_obb_$package.tar.gz"
            adb shell su -c "rm -f '$phone_temp_dir/android_obb_$package.tar.gz'"
            echo "✓ Android/obb restored for $package"
            restored_android_data=true
        fi

        # Android/media
        if sudo test -d "$localandroidpath/media/$package" && sudo test -n "$(sudo ls -A "$localandroidpath/media/$package" 2>/dev/null)"; then
            echo "Restoring Android/media for $package..."
            sudo tar --preserve-permissions --xattrs -czpf "android_media_$package.tar.gz" -C "$localandroidpath/media" "$package"
            adb push "android_media_$package.tar.gz" "$phone_temp_dir/"
            adb shell su -c "mkdir -p '$remoteandroidpath/media'"
            adb shell su -c "'$TAR_BINARY' --preserve-permissions --xattrs -xzf '$phone_temp_dir/android_media_$package.tar.gz' -C '$remoteandroidpath/media/'"
            adb shell su -c "chown -R $app_uid:$app_gid '$remoteandroidpath/media/$package'"
            rm -f "android_media_$package.tar.gz"
            adb shell su -c "rm -f '$phone_temp_dir/android_media_$package.tar.gz'"
            echo "✓ Android/media restored for $package"
            restored_android_data=true
        fi
    else
        echo "Android backup directory not found: $localandroidpath"
    fi

    # STEP 7: Fix all SELinux contexts at once
    echo "Restoring SELinux contexts..."
    adb shell su -c "restorecon -R '/data/data/$package'"
    if [ "$restored_android_data" = true ]; then
        adb shell su -c "restorecon -R '$remoteandroidpath/data/$package' 2>/dev/null || true"
        adb shell su -c "restorecon -R '$remoteandroidpath/obb/$package' 2>/dev/null || true"
        adb shell su -c "restorecon -R '$remoteandroidpath/media/$package' 2>/dev/null || true"
    fi

    # STEP 8: Re-enable the app
    echo "Re-enabling app..."
    adb shell su -c "pm enable $package"

    # STEP 9: Verification
    echo "Verifying restoration..."
    local data_files=$(adb shell su -c "find '/data/data/$package' -type f 2>/dev/null | wc -l")
    echo "✓ Restored $data_files files in /data/data/$package"
    
    if [ "$restored_android_data" = true ]; then
        local android_files=$(adb shell su -c "find '$remoteandroidpath/data/$package' '$remoteandroidpath/obb/$package' '$remoteandroidpath/media/$package' -type f 2>/dev/null | wc -l")
        echo "✓ Restored $android_files files in Android directories"
    fi

    echo "========================================================="
    echo "✓ COMPLETE RESTORATION FINISHED FOR $package"
    echo "The app has been re-enabled and should work properly now."
    echo "========================================================="
    
    return 0 # Indicate success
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

# Debug function for troubleshooting
debug_package_restoration() {
    local package="$1"
    
    echo "========== DEBUG INFO FOR $package =========="
    
    # Check if package is installed
    if adb shell pm list packages | grep -q "package:$package"; then
        echo "✓ Package is installed"
    else
        echo "✗ Package is NOT installed"
    fi
    
    # Check local backup data
    if [ -d "$localpackages$package" ]; then
        local local_file_count=$(sudo find "$localpackages$package" -type f | wc -l)
        echo "✓ Local backup has $local_file_count files"
        
        # Show some sample files
        echo "Sample files in backup:"
        sudo find "$localpackages$package" -type f | head -5
    else
        echo "✗ No local backup data found"
    fi
    
    # Check remote data directory
    local remote_file_count=$(adb shell su -c "find '/data/data/$package' -type f 2>/dev/null | wc -l" 2>/dev/null || echo "0")
    echo "Remote /data/data/$package has $remote_file_count files"
    
    # Check ownership
    local owner=$(adb shell su -c "stat -c '%U:%G' '/data/data/$package' 2>/dev/null" || echo "not found")
    echo "Directory ownership: $owner"
    
    # Check permissions
    local perms=$(adb shell su -c "stat -c '%a' '/data/data/$package' 2>/dev/null" || echo "not found")
    echo "Directory permissions: $perms"
    
    echo "=============================================="
}

# Main script starts here
echo "========================================================="
echo "Android App Restore Script (TWRP Backup) - MODIFIED VERSION"
echo "========================================================="
echo "This script will restore apps from a TWRP backup using coordinated restoration."
echo "This prevents Android/data restoration from interfering with /data/data."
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

# Array to hold names of packages where UID detection failed
packages_with_uid_failure=()

# Process each package using coordinated restoration
echo "Starting coordinated restoration process..."
echo "This prevents data interference between /data/data and Android/data restoration."
echo "You will be prompted for each app."
echo "----------------------------------------"

for package in $packages; do
    current=$((current + 1))
    echo "[$current/$total_packages] Processing..."
    echo "App: $package"

    # Provide a bit more information about the app
    app_name=$(adb shell "dumpsys package $package 2>/dev/null | grep 'applicationInfo' | grep -o 'name=[^ ]*' | cut -d= -f2" 2>/dev/null || echo "Unknown")
    echo "App name: $app_name"

    # Use coordinated restoration function
    restore_pkg_coordinated "$package"
    exit_code=$? # Capture the exit code

    # Check if the specific exit code for UID failure was returned (2)
    if [ $exit_code -eq 2 ]; then
        packages_with_uid_failure+=("$package")
    fi
    
    # Optional: Uncomment the next line for debugging
    # debug_package_restoration "$package"
    
    echo "----------------------------------------"
    sleep 1  # slight pause between packages
done

# Print a summary of all packages that failed due to UID issues
if [ ${#packages_with_uid_failure[@]} -gt 0 ]; then
    echo "========================================================="
    echo "SUMMARY: Packages Skipped Due to UID Detection Failure"
    echo "---------------------------------------------------------"
    echo "The following packages could not be restored because their User ID (UID) could not be determined:"
    for pkg in "${packages_with_uid_failure[@]}"; do
        echo " - $pkg"
    done
    echo "========================================================="
fi

# Clean up temporary directory
echo "Cleaning up temporary directory on phone..."
adb shell "rm -rf $phone_temp_dir"

echo "========================================================="
echo "COORDINATED RESTORATION PROCESS COMPLETED."
echo "All apps have been restored using the fixed method that"
echo "prevents Android/data restoration from interfering with"
echo "previously restored /data/data directories."
echo "========================================================"