use std::{
    fs,
    io::ErrorKind,
    path::{Path, PathBuf},
};

use anyhow::{Context, ensure};
use sha2::{Digest, Sha256};

use super::{DefaultRootfsPreparation, StarryAppCase};

#[derive(PartialEq, Eq)]
pub(super) struct AppRootfsCache(PathBuf);

impl AppRootfsCache {
    pub(super) fn resolve(
        workspace: &Path,
        app: &StarryAppCase,
        arch: &str,
        target: &str,
        config: &DefaultRootfsPreparation,
        base: &Path,
    ) -> anyhow::Result<Self> {
        let mut hash = Sha256::new();
        for token in ["starry-app-rootfs-v1", arch, target] {
            hash_field(&mut hash, token.as_bytes());
        }
        hash.update(config.min_free_mib.to_le_bytes());
        // The prepared base is locally managed and replaced when its source
        // image or boot assets change. Avoid re-reading gigabytes on each hit.
        let metadata = fs::metadata(base)
            .with_context(|| format!("failed to stat base rootfs {}", base.display()))?;
        hash_field(&mut hash, base.as_os_str().as_encoded_bytes());
        hash.update(metadata.len().to_le_bytes());
        hash_field(&mut hash, format!("{:?}", metadata.modified()?).as_bytes());
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            hash.update(metadata.dev().to_le_bytes());
            hash.update(metadata.ino().to_le_bytes());
            hash.update(metadata.ctime().to_le_bytes());
            hash.update(metadata.ctime_nsec().to_le_bytes());
        }
        let prebuild = app
            .prebuild_path
            .as_deref()
            .context("app has no prebuild script")?;
        for path in std::iter::once(prebuild)
            .map(Path::to_path_buf)
            .chain(config.cache_inputs.iter().map(|path| workspace.join(path)))
        {
            ensure!(
                path.is_file(),
                "rootfs cache input is not a file: {}",
                path.display()
            );
            hash_field(&mut hash, path.as_os_str().as_encoded_bytes());
            let contents = fs::read(&path)
                .with_context(|| format!("failed to read rootfs cache input {}", path.display()))?;
            hash_field(&mut hash, &Sha256::digest(contents));
        }
        let key = format!("{:x}", hash.finalize());
        Ok(Self(
            workspace
                .join("tmp/axbuild/starry-app")
                .join(&app.name)
                .join("cache/rootfs")
                .join(format!("{key}.img")),
        ))
    }

    pub(super) fn hit(&self) -> anyhow::Result<Option<PathBuf>> {
        match fs::symlink_metadata(&self.0) {
            Ok(metadata) => {
                ensure!(
                    metadata.is_file() && metadata.len() >= 1024 * 1024,
                    "invalid app rootfs cache image: {}",
                    self.0.display()
                );
                Ok(Some(self.0.clone()))
            }
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => {
                Err(error).with_context(|| format!("failed to inspect {}", self.0.display()))
            }
        }
    }

    pub(super) fn publish(&self, image: &Path) -> anyhow::Result<PathBuf> {
        let parent = self.0.parent().context("app rootfs cache has no parent")?;
        fs::create_dir_all(parent)
            .with_context(|| format!("failed to create {}", parent.display()))?;
        // The source is a synced, verified image on the same filesystem.
        // A hard link publishes it atomically without a second physical copy
        // or overwriting an image a concurrent QEMU may already be using.
        match fs::hard_link(image, &self.0) {
            Ok(()) => Ok(self.0.clone()),
            Err(error) if error.kind() == ErrorKind::AlreadyExists => self
                .hit()?
                .context("app rootfs cache disappeared during publication"),
            Err(error) => {
                Err(error).with_context(|| format!("failed to publish {}", self.0.display()))
            }
        }
    }
}

fn hash_field(hash: &mut Sha256, bytes: &[u8]) {
    hash.update(bytes.len().to_le_bytes());
    hash.update(bytes);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn published_rootfs_reuses_only_matching_inputs() {
        let workspace = tempfile::tempdir().unwrap();
        let root = workspace.path();
        let prebuild = root.join("prebuild.sh");
        let lockfile = root.join("package-lock.json");
        let base = root.join("base.img");
        let image = root.join("prepared.img");
        fs::write(&prebuild, "prepare").unwrap();
        fs::write(&lockfile, "pinned package").unwrap();
        fs::write(&base, "base").unwrap();
        fs::File::create(&image)
            .unwrap()
            .set_len(2 * 1024 * 1024)
            .unwrap();
        let app = StarryAppCase {
            name: "example".into(),
            case_dir: root.to_path_buf(),
            kind: crate::app::starry::types::StarryAppKind::Qemu,
            prebuild_path: Some(prebuild),
            requires: Vec::new(),
            benchmark: false,
        };
        let config = DefaultRootfsPreparation {
            cache_inputs: vec!["package-lock.json".into()],
            ..DefaultRootfsPreparation::default()
        };
        let resolve = || {
            AppRootfsCache::resolve(root, &app, "x86_64", "x86_64-unknown-none", &config, &base)
                .unwrap()
        };
        let cache = resolve();
        assert!(cache.hit().unwrap().is_none());
        let published = cache.publish(&image).unwrap();
        assert_eq!(cache.publish(&image).unwrap(), published);
        fs::remove_file(image).unwrap();
        assert_eq!(resolve().hit().unwrap(), Some(published));
        fs::write(lockfile, "updated package").unwrap();
        assert!(resolve().hit().unwrap().is_none());
    }
}
