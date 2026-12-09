//! The folder one run of a selection case's agent works in. By default it is a
//! private copy of the case's `workspace`, so the case's own folder is never
//! the agent's working directory: an agent writes files, and a fixture a run
//! can change is a fixture the next run reads differently. A case that sets
//! `workspace_in_place` instead hands over a folder its caller prepared and
//! disposes of, and the run works in that folder as it is.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use crate::error::{Error, Result};

/// The folder a selection case's run hands the agent: a fresh copy of the
/// case's `workspace`, or — for a `workspace_in_place` case — that folder
/// itself, which skilltest neither writes to nor removes.
pub(crate) enum RunWorkspace {
    /// A private copy, removed when this value is dropped.
    Copy(WorkspaceCopy),
    /// The case's own folder, as an absolute, symlink-free path.
    InPlace(PathBuf),
}

impl RunWorkspace {
    /// The folder for one run over `source`: `source` itself when `in_place`,
    /// otherwise a fresh copy of it.
    ///
    /// # Errors
    /// [`Error::Io`] when `source` cannot be resolved or copied, and
    /// [`Error::Invalid`] when a copy would never finish (see [`WorkspaceCopy::of`]).
    pub(crate) fn for_case(source: &Path, in_place: bool) -> Result<Self> {
        if in_place {
            let dir = source.canonicalize().map_err(|source_err| Error::Io {
                path: source.to_path_buf(),
                source: source_err,
            })?;
            Ok(Self::InPlace(dir))
        } else {
            WorkspaceCopy::of(source).map(Self::Copy)
        }
    }

    /// The folder's absolute path.
    pub(crate) fn dir(&self) -> &Path {
        match self {
            Self::Copy(copy) => copy.dir(),
            Self::InPlace(dir) => dir,
        }
    }
}

/// A fresh temporary copy of a workspace folder, removed when dropped — so
/// every exit path of a run, errors included, cleans it up.
pub(crate) struct WorkspaceCopy {
    /// The temporary directory this copy owns and removes.
    root: PathBuf,
    /// The copy itself: `root` resolved to an absolute, symlink-free path, as
    /// the agent's harness will report its own working directory.
    dir: PathBuf,
}

impl WorkspaceCopy {
    /// Copy `source` (a directory) into a new temporary directory.
    ///
    /// # Errors
    /// [`Error::Io`] when the temporary directory cannot be created or a file
    /// under `source` cannot be read or written.
    pub(crate) fn of(source: &Path) -> Result<Self> {
        static NONCE: AtomicU64 = AtomicU64::new(0);
        let root = std::env::temp_dir().join(format!(
            "skilltest-workspace-{}-{}",
            std::process::id(),
            NONCE.fetch_add(1, Ordering::Relaxed)
        ));
        let io = |path: &Path| {
            let path = path.to_path_buf();
            move |source| Error::Io { path, source }
        };
        // `create_dir`, not `create_dir_all`: the copy must be a directory
        // nothing else already put files in.
        std::fs::create_dir(&root).map_err(io(&root))?;
        // Owned from here, so a failed copy still removes what it wrote.
        let mut copy = WorkspaceCopy {
            dir: root.clone(),
            root,
        };
        copy.dir = copy.root.canonicalize().map_err(io(&copy.root))?;
        copy_tree(source, &copy.dir, &mut Vec::new())?;
        Ok(copy)
    }

    /// The copy's absolute path.
    pub(crate) fn dir(&self) -> &Path {
        &self.dir
    }
}

impl Drop for WorkspaceCopy {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// Copy every entry under `from` into the existing directory `to`. A link is
/// followed and what it points at is copied in its place, on every platform:
/// the copy holds no link, so nothing the agent writes can leave it for the
/// case's own folder or anywhere else a link led.
///
/// `above` holds the resolved directories being copied down to `from`; a link
/// back into one of them would never finish copying, so it is refused.
fn copy_tree(from: &Path, to: &Path, above: &mut Vec<PathBuf>) -> Result<()> {
    let io = |path: &Path| {
        let path = path.to_path_buf();
        move |source| Error::Io { path, source }
    };
    let resolved = from.canonicalize().map_err(io(from))?;
    if above.contains(&resolved) {
        return Err(Error::Invalid(format!(
            "workspace entry {} links back to a folder that contains it ({}), so it cannot be \
             copied; remove the link or point it outside its own parents",
            from.display(),
            resolved.display()
        )));
    }
    above.push(resolved);
    for entry in std::fs::read_dir(from).map_err(io(from))? {
        let entry = entry.map_err(io(from))?;
        let source = entry.path();
        let target = to.join(entry.file_name());
        // `metadata` follows a link, so a dangling one is an error naming it.
        if std::fs::metadata(&source).map_err(io(&source))?.is_dir() {
            std::fs::create_dir(&target).map_err(io(&target))?;
            copy_tree(&source, &target, above)?;
        } else {
            std::fs::copy(&source, &target).map_err(io(&source))?;
        }
    }
    above.pop();
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copies_the_tree_and_removes_it_on_drop() {
        let source = std::env::temp_dir().join(format!("skilltest-ws-src-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&source);
        std::fs::create_dir_all(source.join(".claude/skills/a")).unwrap();
        std::fs::write(source.join("AGENTS.md"), "agents").unwrap();
        std::fs::write(source.join(".claude/skills/a/SKILL.md"), "skill").unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink("AGENTS.md", source.join("CLAUDE.md")).unwrap();

        let copy = WorkspaceCopy::of(&source).unwrap();
        let dir = copy.dir().to_path_buf();
        assert!(dir.is_absolute());
        assert_ne!(dir, source);
        assert_eq!(
            std::fs::read_to_string(dir.join("AGENTS.md")).unwrap(),
            "agents"
        );
        assert_eq!(
            std::fs::read_to_string(dir.join(".claude/skills/a/SKILL.md")).unwrap(),
            "skill"
        );
        // A link is copied as what it points at, never as a link.
        #[cfg(unix)]
        {
            let linked = dir.join("CLAUDE.md");
            assert!(!linked.symlink_metadata().unwrap().file_type().is_symlink());
            assert_eq!(std::fs::read_to_string(linked).unwrap(), "agents");
        }
        // A write in the copy never reaches the source.
        std::fs::write(dir.join("AGENTS.md"), "changed").unwrap();
        assert_eq!(
            std::fs::read_to_string(source.join("AGENTS.md")).unwrap(),
            "agents"
        );

        drop(copy);
        assert!(!dir.exists(), "the copy is removed with its owner");
        std::fs::remove_dir_all(&source).unwrap();
    }

    #[test]
    fn a_missing_source_is_an_io_error_and_leaves_nothing_behind() {
        let missing =
            std::env::temp_dir().join(format!("skilltest-ws-none-{}", std::process::id()));
        assert!(matches!(WorkspaceCopy::of(&missing), Err(Error::Io { .. })));
    }

    #[test]
    fn an_in_place_workspace_is_the_folder_itself_and_survives_the_run() {
        let source =
            std::env::temp_dir().join(format!("skilltest-ws-inplace-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&source);
        std::fs::create_dir_all(&source).unwrap();
        std::fs::write(source.join("AGENTS.md"), "agents").unwrap();

        let run = RunWorkspace::for_case(&source, true).unwrap();
        assert_eq!(run.dir(), source.canonicalize().unwrap());
        drop(run);
        assert!(source.join("AGENTS.md").exists(), "nothing is removed");

        let copied = RunWorkspace::for_case(&source, false).unwrap();
        assert_ne!(copied.dir(), source.canonicalize().unwrap());
        std::fs::remove_dir_all(&source).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn a_link_back_to_a_containing_folder_is_refused() {
        let source = std::env::temp_dir().join(format!("skilltest-ws-loop-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&source);
        std::fs::create_dir_all(source.join("nested")).unwrap();
        std::os::unix::fs::symlink("..", source.join("nested/up")).unwrap();

        let Err(Error::Invalid(message)) = WorkspaceCopy::of(&source) else {
            panic!("a workspace that contains itself must be refused");
        };
        assert!(message.contains("links back to a folder that contains it"));
        std::fs::remove_dir_all(&source).unwrap();
    }
}
