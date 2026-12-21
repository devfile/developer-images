#!/bin/bash

# Replace /home/tooling/* path to /home/user/* path
replace_user_home() {
  echo "$1" | sed "s|^/home/tooling|$HOME|"
}

jdk_import_ca_bundle() {
  CA_BUNDLE="${JDK_CA_BUNDLE:-/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem}"
  KEYSTORE_PASSWORD="${JDK_KEYSTORE_PASSWORD:-changeit}"

  if ! command -v keytool >/dev/null 2>&1; then
    return
  fi

  if [ ! -f "$CA_BUNDLE" ]; then
    echo "[jdk] Failed to import CA certificates from ${CA_BUNDLE}. File doesn't exist"
    return
  fi

  bundle_name=$(basename "$CA_BUNDLE")
  certs_imported=0
  cert_index=0
  tmp_file=/tmp/cert.pem
  is_cert=false
  echo "[jdk] Importing certificates..."
  while IFS= read -r line; do
    if [ "$line" = "-----BEGIN CERTIFICATE-----" ]; then
      is_cert=true
      cert_index=$((cert_index+1))
      echo "$line" > ${tmp_file}
    elif [ "$line" = "-----END CERTIFICATE-----" ]; then
      is_cert=false
      echo "$line" >> ${tmp_file}
      if keytool -import -trustcacerts -cacerts -storepass "$KEYSTORE_PASSWORD" -noprompt -alias "${bundle_name}_${cert_index}" -file $tmp_file; then
        certs_imported=$((certs_imported+1))
      fi
      certs_imported=$((certs_imported+1))
    elif [ "$is_cert" = true ]; then
      echo "$line" >> ${tmp_file}
    fi
  done < "$CA_BUNDLE"

  echo "[jdk] Imported ${certs_imported} certificates from ${CA_BUNDLE}"
  rm -f $tmp_file
}

# Ensure $HOME exists when starting
if [ ! -d "${HOME}" ]; then
  mkdir -p "${HOME}"
fi

# Configure container builds to use vfs or fuse-overlayfs
if [ ! -d "${HOME}/.config/containers" ]; then
  mkdir -p ${HOME}/.config/containers
  if [ -c "/dev/fuse" ] && [ -f "/usr/bin/fuse-overlayfs" ]; then
    (echo '[storage]';echo 'driver = "overlay"';echo '[storage.options.overlay]';echo 'mount_program = "/usr/bin/fuse-overlayfs"') > ${HOME}/.config/containers/storage.conf
  else
    (echo '[storage]';echo 'driver = "vfs"') > "${HOME}"/.config/containers/storage.conf
  fi
fi

# Setup $PS1 for a consistent and reasonable prompt
if [ -w "${HOME}" ] && [ ! -f "${HOME}"/.bashrc ]; then
  echo "PS1='[\u@\h \W]\$ '" > "${HOME}"/.bashrc
fi

# Add current (arbitrary) user to /etc/passwd and /etc/group
if ! whoami &> /dev/null; then
  if [ -w /etc/passwd ]; then
    echo "${USER_NAME:-user}:x:$(id -u):0:${USER_NAME:-user} user:${HOME}:/bin/bash" >> /etc/passwd
    echo "${USER_NAME:-user}:x:$(id -u):" >> /etc/group
  fi
fi

# The user namespace is created when `UserNamespacesSupport` feature is enabled and `hostUsers` is set to false in Pod spec.
# See for more details:
# - https://kubernetes.io/docs/concepts/workloads/pods/user-namespaces/#introduction
# Assume, that HOST_USERS environment variable is provided and is set to false in that case.
# If so, update /etc/sub*id files to reflect the valid UID/GID range.
if [ "${HOST_USERS}" == "false" ]; then
  echo "Running in a user namespace"
  if [ -f /proc/self/uid_map ]; then
    # Typical output of `/proc/self/uid_map`:
    # 1. When NOT running in a user namespace:
    #         0          0 4294967295
    # 2. When running in a user namespace:
    #         0 1481179136      65536
    # 3. When container is run in a user namespace:
    #         0       1000          1
    #         1       1001      64535
    # We can use the content of /proc/self/uid_map to detect if we are running in a user namespace.
    # However, to keep things simple, we will rely on HOST_USERS environment variable only.
    # This way, we avoid breaking anything.
    echo "/proc/self/uid_map content: $(cat /proc/self/uid_map)"
  fi

  # Why do we need to update /etc/sub*id files?
  # We are already in the user namespace, so we know there are at least 65536 UIDs/GIDs available.
  # For more details, see:
  # - https://kubernetes.io/docs/concepts/workloads/pods/user-namespaces/#id-count-for-each-of-pods
  # Podman needs to create a new user namespace for any container being launched and map the container's user
  # and group IDs (UID/GID) to the corresponding user on the current namespace.
  # For the mapping, podman refers to the /etc/sub*id files.
  # For more details, see:
  # - https://man7.org/linux/man-pages/man5/subuid.5.html
  # So if the user ID exceeds the size of the user namespace, it cannot be mapped.
  # If that's the case, podman commands would fail.

  # The number of UIDs/GIDs in the pod's user namespace is at least 65536, but it can be extended
  # using the kubelet configuration (`userNamespaces.idsPerPod`).
  # See for more details:
  # - https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/#kubelet-config-k8s-io-v1beta1-UserNamespaces
  # So the actual size of the ID range is read from /proc/self/uid_map and /proc/self/gid_map.
  # Falls back to 65536 if the map can't be read.

  # To ensure the provided user ID stays within this range, `runAsUser` in the Pod spec should be set to a value
  # below the size of the user namespace (65536 by default).
  # In OpenShift, the Container Security Context Constraint (SCC) should be created accordingly.
  if whoami &> /dev/null; then
    echo "User information: $(id)"

    USER_ID=$(id -u)
    USER_NAME=$(whoami)
    START_ID=$(( USER_ID + 1 ))

    # Prints the size of the contiguous ID range, starting from 0, that is mapped in the given /proc/self/*id_map file.
    # Falls back to 65536 if the map can't be read or if it maps the full ID range,
    # which means the process is NOT running in a user namespace.
    id_map_size() {
      local size
      size=$(sort -n -k1,1 "$1" 2>/dev/null | awk 'BEGIN { end = 0 } { if ($1 <= end && $1 + $3 > end) end = $1 + $3 } END { print end }')
      if [[ "${size}" =~ ^[0-9]+$ ]] && [ "${size}" -gt 0 ] && [ "${size}" -lt 4294967295 ]; then
        echo "${size}"
      else
        echo 65536
      fi
    }

    update_sub_ids_file() {
      local file="$1"
      local size="$2"
      if [ "${START_ID}" -lt "${size}" ] && [ -w "${file}" ]; then
        echo "${USER_NAME}:${START_ID}:$(( size - START_ID ))" > "${file}"
        echo "${file} updated: $(cat "${file}")"
      else
        echo "WARNING: ${file} not updated (UID ${USER_ID}, user namespace size ${size}), nested podman may fail"
      fi
    }

    update_sub_ids_file /etc/subuid "$(id_map_size /proc/self/uid_map)"
    update_sub_ids_file /etc/subgid "$(id_map_size /proc/self/gid_map)"
  fi
fi

source kubedock_setup


# Stow
## Required for https://github.com/eclipse/che/issues/22412

# /home/user/ will be mounted to by a PVC if persistUserHome is enabled
mountpoint -q /home/user/; HOME_USER_MOUNTED=$?

# This file will be created after stowing, to guard from executing stow everytime the container is started
STOW_COMPLETE=/home/user/.stow_completed

if [ $HOME_USER_MOUNTED -eq 0 ] && [ ! -f $STOW_COMPLETE ]; then
    # There may be regular, non-symlink files in /home/user that match the
    # pathing of files in /home/tooling. Stow will error out when it tries to
    # stow on top of that. Instead, we can append to the current
    # /home/tooling/.stow-local-ignore file to ignore pre-existing,
    # non-symlinked files in /home/user that match those in /home/tooling before
    # we run stow.
    #
    # Create two text files containing a sorted path-based list of files in
    # /home/tooling and /home/user. Cut off "/home/user" and "/home/tooling" and
    # only get the sub-paths so we can do a proper comparison
    #
    # In the case of /home/user, we want regular file types and not symbolic
    # links. 
    find /home/user -type f -xtype f -print  | sort | sed 's|/home/user||g' > /tmp/user.txt
    find /home/tooling -print | sort | sed 's|/home/tooling||g' > /tmp/tooling.txt
    # We compare the two files, trying to find files that exist in /home/user
    # and /home/tooling. Being that the files that get flagged here are not
    # already synlinks, we will want to ignore them.
    IGNORE_FILES="$(comm -12 /tmp/user.txt /tmp/tooling.txt)"
    # We no longer require the file lists, so remove them
    rm /tmp/user.txt /tmp/tooling.txt
    # For each file we need to ignore, append them to
    # /home/tooling/.stow-local-ignore.
    for f in $IGNORE_FILES; do echo "${f}" >> /home/tooling/.stow-local-ignore;done
    # We are now ready to run stow
    #
    # Create symbolic links from /home/tooling/ -> /home/user/
    stow . -t /home/user/ -d /home/tooling/ --no-folding -v 2 > /tmp/stow.log 2>&1
    touch $STOW_COMPLETE
fi

# Read .copy-files and copy files from /home/tooling to /home/user
if [ -f "/home/tooling/.copy-files" ]; then
    echo "Processing .copy-files..."
    while IFS= read -r line || [[ -n "$line" ]]; do
        # Skip empty and commented lines
        [[ -z "$line" || "$line" == \#* ]] && continue

        if [ -e "/home/tooling/$line" ]; then
            tooling_path=$(realpath "/home/tooling/$line")
            
            # Determine target path based on whether source is a directory
            if [ -d "$tooling_path" ]; then
                # For directories: copy to parent directory (e.g., dir1/dir2 -> /home/user/dir1/)
                target_parent=$(dirname "${HOME}/${line}")
                target_full="$target_parent/$(basename "$tooling_path")"
                
                # Skip if target directory already exists
                if [ -d "$target_full" ]; then
                    echo "Directory $target_full already exists, skipping..."
                    continue
                fi
                
                echo "Copying directory $tooling_path to $target_parent/"
                mkdir -p "$target_parent"
                cp --no-clobber -r "$tooling_path" "$target_parent/"
            else
                # For files: copy to exact target path
                target_full="${HOME}/${line}"
                target_parent=$(dirname "$target_full")

                # Skip if target file already exists
                if [ -e "$target_full" ]; then
                    echo "File $target_full already exists, skipping..."
                    continue
                fi
                
                echo "Copying file $tooling_path to $target_full"
                mkdir -p "$target_parent"
                cp --no-clobber -r "$tooling_path" "$target_full"
            fi
        else
            echo "Warning: /home/tooling/$line does not exist, skipping..."
        fi
    done < /home/tooling/.copy-files
    echo "Finished processing .copy-files."
else
    echo "No .copy-files found, skipping copy operation."
fi

# Create symlinks from /home/tooling/.config to /home/user/.config
# Only create symlinks for files that don't already exist in destination.
# This is done because stow ignores the .config directory.
if [ -d /home/tooling/.config ]; then
    echo "Creating .config symlinks for files that don't already exist..."
    
    # Find all files recursively in /home/tooling/.config
    find /home/tooling/.config -type f | while read -r file; do
        # Get the relative path from /home/tooling/.config
        relative_path="${file#/home/tooling/.config/}"
        
        # Determine target path in /home/user/.config
        target_file="${HOME}/.config/${relative_path}"
        target_dir=$(dirname "$target_file")
        
        # Only create symlink if target file doesn't exist
        if [ ! -e "$target_file" ]; then
            # Create target directory if it doesn't exist
            mkdir -p "$target_dir"
            # Create symbolic link
            ln -s "$file" "$target_file"
            echo "Created symlink: $target_file -> $file"
        else
            echo "File $target_file already exists, skipping..."
        fi
    done
    
    echo "Finished creating .config symlinks."
fi

jdk_import_ca_bundle &

exec "$@"
