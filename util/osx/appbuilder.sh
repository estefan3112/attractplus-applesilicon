#!/bin/bash

echo "STEP 1 - PREPARE BUNDLE FOLDERS"

# Default to "artifacts" if not provided, as buildpath
buildpath=${1:-"artifacts"}

echo "Build Path: $buildpath"

# Define folder path variables
bundlehome="$buildpath/Attract Mode Plus.app"
bundlecontent="$bundlehome"/Contents
bundlelibs="$bundlecontent"/libs

# Clean up previous builds
rm -Rf "$bundlehome"

# Create the app bundle folders
mkdir -p "$bundlehome" "$bundlecontent" "$bundlelibs"
mkdir -p "$bundlecontent"/MacOS "$bundlecontent"/Resources "$bundlecontent"/share "$bundlecontent"/share/attract

echo "STEP 2 - EXECUTABLE AND LIBRARY HANDLING"

# Use the passed or default 'basedir' as the executable path
basedir=${2:-"am"}
attractname="$basedir/attractplus"  # Executable path

# Check if the executable exists
if [ ! -f "$attractname" ]; then
  echo "Error: Executable $attractname does not exist!"
  exit 1
fi

# Initialize arrays to track libraries
VISITED=()
RESOLVED=()

# Function to recursively resolve library dependencies
resolve_links() {
  local file="$1"
  [[ ! -f "$file" ]] && return
  [[ " ${VISITED[*]} " =~ " ${file} " ]] && return

  VISITED+=("$file")

  local links
  links=$(otool -L "$file" | tail -n +2 | awk '{print $1}')

  while IFS= read -r lib; do
    local resolved=""

    # --- Try pkg-config if still unresolved and lib is @rpath/... ---
    if [[ -z "$resolved" && "$lib" == @rpath/* ]]; then
      local libfile="${lib#@rpath/}"
      local base="${libfile%%.dylib*}"         # e.g. libwebp.7 or libwebp.0.1
      base="${base%%.*}"                       # extract just the base, e.g. libwebp
      echo "Running pkg-config --libs-only-L for: $base"
      local pkg_lib
      pkg_lib=$(pkg-config --libs-only-L "$base" 2>/dev/null)
      echo "pkg-config result for $base: $pkg_lib"

      if [[ -n "$pkg_lib" ]]; then
        local pkg_dir="${pkg_lib#-L}"
        local candidate="$pkg_dir/$libfile"
        if [[ -f "$candidate" ]]; then
          resolved="$candidate"
        fi
      fi
    fi

    # --- Try absolute path as-is ---
    if [[ -z "$resolved" && -f "$lib" ]]; then
      resolved="$lib"
    fi

    # --- Try rpath entries in binary ---
    if [[ -z "$resolved" && "$lib" == @rpath/* ]]; then
      local rpaths
      rpaths=$(otool -l "$file" | awk '
        $1 == "cmd" && $2 == "LC_RPATH" {r=1}
        r && $1 == "path" {print $2; r=0}
      ')
      for rpath in $rpaths; do
        local candidate="$rpath/${lib#@rpath/}"
        if [[ -f "$candidate" ]]; then
          resolved="$candidate"
          break
        fi
      done
    fi

    # --- Store and recurse ---
    if [[ -n "$resolved" && ! " ${RESOLVED[*]} " =~ " ${resolved} " ]]; then
      RESOLVED+=("$resolved")
      resolve_links "$resolved"
    fi
  done <<< "$links"
}

# Start resolving libraries from the executable
resolve_links "$attractname"

echo "STEP 3 - COPYING LIBRARIES TO BUNDLE"

for lib in "${RESOLVED[@]}"; do
  lib_name=$(basename "$lib")
  if [[ ! -f "$bundlelibs/$lib_name" ]]; then
    echo "Copying $lib to $bundlelibs/$lib_name"
    cp -v "$lib" "$bundlelibs/$lib_name"
  fi
done

echo "STEP 4 - UPDATING LIBRARY PATHS"

# Update library paths in the executable and all resolved libraries
# Change paths for all copied libraries
libsarray=( $(ls "$bundlecontent"/libs) )
for str in ${libsarray[@]}; do
   echo fixing $str
   subarray=( $(otool -L "$bundlelibs"/$str | tail -n +2 | grep '/opt/homebrew\|@rpath' | awk -F' ' '{print $1}') )
   subarray_fix=( $(otool -L "$bundlelibs"/$str | tail -n +2 | grep '/opt/homebrew\|@rpath' | awk -F' ' '{print $1}') )

	for enum in ${!subarray[@]}; do
      str3=$( basename "${subarray[enum]}" )
      str2="${subarray[enum]}"
      install_name_tool -change $str2 @loader_path/../libs/$str3 "$bundlelibs"/$str 2>/dev/null
   done
   install_name_tool -id @loader_path/../libs/$str "$bundlelibs"/$str 2>/dev/null
done

echo "Library paths updated successfully!"

echo STEP 5 - POPULATE BUNDLE FOLDER

# Copy assets to bundle folder
# cp -r $basedir/config "$bundlecontent"/
cp -a $basedir/config/ "$bundlecontent"/share/attractplus
cp -a $basedir/attractplus "$bundlecontent"/MacOS/
cp -a $basedir/util/osx/attractplus.icns "$bundlecontent"/Resources/
cp -a $basedir/util/osx/AppIcon.icns "$bundlecontent"/Resources/
cp -a $basedir/util/osx/Assets.car "$bundlecontent"/Resources/
cp -a $basedir/util/osx/launch.sh "$bundlecontent"/MacOS/
#cp "$bundlelibs"/libfreetype.6.dylib "$bundlelibs"/freetype

chmod +x "$bundlecontent"/MacOS/*

# Prepare plist file
LASTTAG=$(git -C $basedir/ describe --tag --abbrev=0)
VERSION=$(git -C $basedir/ describe --tag | sed 's/-[^-]\{8\}$//')
BUNDLEVERSION=${VERSION//[v-]/.}; BUNDLEVERSION=${BUNDLEVERSION#"."}
SHORTVERSION=${LASTTAG//v/}

sed -e 's/%%SHORTVERSION%%/'${SHORTVERSION}'/' -e 's/%%BUNDLEVERSION%%/'${BUNDLEVERSION}'/' $basedir/util/osx/Info.plist > "$bundlecontent"/Info.plist

echo STEP 6 - FIX ATTRACTPLUS EXECUTABLE

# Update rpath in the executable to point to the new libs folder inside the app bundle
install_name_tool -add_rpath "@executable_path/../libs" "$attractname"

# List libraries linked in attractplus
attractlibs=( $(otool -L $attractname | tail -n +2 | grep '/opt/homebrew\|@rpath' | awk -F' ' '{print $1}') )

# Apply new links to libraries
for str in ${attractlibs[@]}; do
   str2=$( basename "$str" )
   install_name_tool -change $str @loader_path/../libs/$str2 "$bundlecontent"/MacOS/attractplus
done
#codesign --force -s - "$bundlecontent"/MacOS/attractplus

echo STEP 6b - BUNDLE MOLTENVK

# The SDL3 GPU backend renders through Vulkan, which macOS only provides via MoltenVK.
# SDL looks for it at @executable_path/../Frameworks/libMoltenVK.dylib first.
moltenvk=""
for candidate in \
	"$(brew --prefix molten-vk 2>/dev/null)/lib/libMoltenVK.dylib" \
	/opt/homebrew/lib/libMoltenVK.dylib \
	/usr/local/lib/libMoltenVK.dylib \
	/opt/local/lib/libMoltenVK.dylib; do
	if [[ -f "$candidate" ]]; then
		moltenvk="$candidate"
		break
	fi
done

if [[ -n "$moltenvk" ]]; then
	mkdir -p "$bundlecontent"/Frameworks
	cp -L "$moltenvk" "$bundlecontent"/Frameworks/libMoltenVK.dylib
	chmod u+w "$bundlecontent"/Frameworks/libMoltenVK.dylib
	install_name_tool -id @executable_path/../Frameworks/libMoltenVK.dylib "$bundlecontent"/Frameworks/libMoltenVK.dylib
	echo "Bundled $moltenvk"
	if otool -L "$bundlecontent"/Frameworks/libMoltenVK.dylib | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/opt/local'; then
		echo "WARNING: libMoltenVK.dylib depends on the libraries listed above, which are not bundled"
	fi
else
	echo "WARNING: libMoltenVK.dylib not found (brew install molten-vk) - the app will not be able to render"
fi

echo STEP 6c - BUNDLE KOSMICKRISP ON APPLE SILICON

# KosmicKrisp is LunarG's conformant Vulkan driver for Apple Silicon (macOS 26+, Metal 4).
# It is used through the Vulkan loader, so both go into Contents/Frameworks and the driver
# manifest into Contents/Resources/vulkan/icd.d. At startup the app picks KosmicKrisp on
# macOS 26+ and falls back to MoltenVK otherwise (see fe_sdl3_gpu.cpp).
# Sources: brew install vulkan-loader mesa (Homebrew's Mesa includes KosmicKrisp on macOS 26+).
if [[ "$(lipo -archs "$attractname" 2>/dev/null)" == *arm64* ]]; then
	vkloader="$(brew --prefix vulkan-loader 2>/dev/null)/lib/libvulkan.1.dylib"
	kkdriver="$(brew --prefix mesa 2>/dev/null)/lib/libvulkan_kosmickrisp.dylib"
	kkicd=$(ls "$(brew --prefix mesa 2>/dev/null)"/share/vulkan/icd.d/*kosmickrisp*.json 2>/dev/null | head -n 1)

	if [[ -f "$vkloader" && -f "$kkdriver" && -n "$kkicd" ]]; then
		mkdir -p "$bundlecontent"/Frameworks "$bundlecontent"/Resources/vulkan/icd.d
		cp -L "$vkloader" "$bundlecontent"/Frameworks/libvulkan.1.dylib
		cp -L "$kkdriver" "$bundlecontent"/Frameworks/libvulkan_kosmickrisp.dylib
		chmod u+w "$bundlecontent"/Frameworks/libvulkan.1.dylib "$bundlecontent"/Frameworks/libvulkan_kosmickrisp.dylib
		install_name_tool -id @executable_path/../Frameworks/libvulkan.1.dylib "$bundlecontent"/Frameworks/libvulkan.1.dylib
		install_name_tool -id @executable_path/../Frameworks/libvulkan_kosmickrisp.dylib "$bundlecontent"/Frameworks/libvulkan_kosmickrisp.dylib

		# Copy Homebrew libraries the driver depends on into libs/ and point it there
		for vkfile in "$bundlecontent"/Frameworks/libvulkan.1.dylib "$bundlecontent"/Frameworks/libvulkan_kosmickrisp.dylib; do
			RESOLVED=()
			VISITED=()
			resolve_links "$vkfile"
			for dep in "${RESOLVED[@]}"; do
				dep_name=$(basename "$dep")
				if [[ ! -f "$bundlelibs/$dep_name" ]]; then
					cp -L "$dep" "$bundlelibs/$dep_name"
					chmod u+w "$bundlelibs/$dep_name"
					install_name_tool -id @loader_path/../libs/$dep_name "$bundlelibs/$dep_name" 2>/dev/null
					for sub in $(otool -L "$bundlelibs/$dep_name" | tail -n +2 | grep '/opt/homebrew\|/usr/local\|@rpath' | awk '{print $1}'); do
						install_name_tool -change "$sub" @loader_path/../libs/$(basename "$sub") "$bundlelibs/$dep_name" 2>/dev/null
					done
				fi
			done
			for sub in $(otool -L "$vkfile" | tail -n +2 | grep '/opt/homebrew\|/usr/local\|@rpath' | awk '{print $1}'); do
				install_name_tool -change "$sub" @loader_path/../libs/$(basename "$sub") "$vkfile" 2>/dev/null
			done
		done

		# Driver manifest, with library_path relative to the manifest itself
		sed -E 's#"library_path"[[:space:]]*:[[:space:]]*"[^"]*"#"library_path": "../../../Frameworks/libvulkan_kosmickrisp.dylib"#' \
			"$kkicd" > "$bundlecontent"/Resources/vulkan/icd.d/kosmickrisp_icd.json
		echo "Bundled $vkloader, $kkdriver and $kkicd"

		if otool -L "$bundlecontent"/Frameworks/*.dylib | grep -E '/opt/homebrew|/usr/local/(opt|Cellar)'; then
			echo "WARNING: Vulkan libraries still reference the Homebrew paths listed above"
		fi
	else
		echo "NOTE: KosmicKrisp not bundled (needs: brew install vulkan-loader mesa, on macOS 26+) - the app will use MoltenVK"
	fi
fi

echo STEP 7 - RENAME ARTIFACT TO v${SHORTVERSION}

newappname="$buildpath/Attract-Mode Plus v${SHORTVERSION}.app"
mv "$bundlehome" "$newappname"

signapp=${3:-"no"}

if [[ $signapp == "yes" ]]
then
	echo STEP 8 - AD HOC SIGNING
	libsarray=( $(ls "$newappname/Contents/libs") )
	for str in ${libsarray[@]}; do
		codesign --force -s - "$newappname/Contents/libs/$str"
	done
	for fw in "$newappname"/Contents/Frameworks/*.dylib; do
		[[ -f "$fw" ]] && codesign --force -s - "$fw"
	done
	codesign --force -s - "$newappname/Contents/MacOS/attractplus"
	codesign --force -s - "$newappname"
fi

echo ALL DONE
