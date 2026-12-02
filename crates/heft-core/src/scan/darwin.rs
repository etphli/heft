use std::{
    ffi::{CString, OsStr},
    fs::Metadata as FileMetadata,
    io,
    marker::PhantomData,
    mem::MaybeUninit,
    os::{
        fd::{AsFd, AsRawFd, BorrowedFd, FromRawFd, OwnedFd},
        macos::fs::MetadataExt,
        unix::ffi::OsStrExt,
    },
    path::{Component, Path},
};

use libc::{
    ATTR_CMN_DEVID, ATTR_CMN_FILEID, ATTR_CMN_FLAGS, ATTR_CMN_MODTIME, ATTR_CMN_NAME,
    ATTR_CMN_OBJTYPE, ATTR_CMN_RETURNED_ATTRS, ATTR_DIR_ALLOCSIZE, ATTR_DIR_MOUNTSTATUS,
    ATTR_FILE_ALLOCSIZE, ATTR_FILE_DATALENGTH, ATTR_FILE_LINKCOUNT,
};

use super::NodeKind;

const ATTR_CMN_ERROR: u32 = 0x2000_0000;
// sys/stat.h calls this SF_DATALESS on macOS.
const DATALESS: u32 = 0x4000_0000;
const FIRMLINK: u32 = 0x0080_0000;
const DIR_OPEN_FLAGS: i32 =
    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC | libc::O_NOFOLLOW_ANY;

const COMMON_METADATA: u32 =
    ATTR_CMN_DEVID | ATTR_CMN_FILEID | ATTR_CMN_FLAGS | ATTR_CMN_MODTIME | ATTR_CMN_OBJTYPE;
const FILE_METADATA: u32 = ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH | ATTR_FILE_LINKCOUNT;

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub(super) struct Identity {
    pub inode: u64,
    pub device: libc::dev_t,
}

#[derive(Clone, Copy)]
pub(super) struct Metadata {
    pub identity: Identity,
    pub kind: NodeKind,
    pub mtime: i64,
    pub flags: u32,
    pub alloc_bytes: u64,
    pub apparent_bytes: u64,
    pub links: u32,
    pub mount_point: bool,
}

impl Metadata {
    pub fn is_dataless(self) -> bool {
        self.flags & DATALESS != 0
    }

    pub fn is_firmlink(self) -> bool {
        self.flags & FIRMLINK != 0
    }
}

impl From<libc::stat> for Metadata {
    fn from(stat: libc::stat) -> Self {
        let kind = match stat.st_mode & libc::S_IFMT {
            libc::S_IFDIR => NodeKind::Directory,
            libc::S_IFREG => NodeKind::File,
            libc::S_IFLNK => NodeKind::Symlink,
            _ => NodeKind::Other,
        };
        Self {
            identity: Identity {
                device: stat.st_dev,
                inode: stat.st_ino,
            },
            kind,
            mtime: stat.st_mtime,
            flags: stat.st_flags,
            alloc_bytes: (stat.st_blocks.max(0) as u64).saturating_mul(512),
            apparent_bytes: if kind == NodeKind::File {
                stat.st_size.max(0) as u64
            } else {
                0
            },
            links: u32::from(stat.st_nlink),
            mount_point: false,
        }
    }
}

pub(super) fn open_dir(path: &Path) -> io::Result<OwnedFd> {
    match open_dir_at(libc::AT_FDCWD, path.as_os_str()) {
        Err(error) if error.raw_os_error() == Some(libc::ENAMETOOLONG) => {
            let mut fd = open_dir_at(libc::AT_FDCWD, OsStr::new("/"))?;
            for component in path.components() {
                match component {
                    Component::Normal(part) => fd = open_dir_at(fd.as_raw_fd(), part)?,
                    Component::ParentDir => fd = open_dir_at(fd.as_raw_fd(), OsStr::new(".."))?,
                    _ => (),
                }
            }
            Ok(fd)
        }
        result => result,
    }
}

fn open_dir_at(at: i32, path: &OsStr) -> io::Result<OwnedFd> {
    let path = CString::new(path.as_bytes())?;
    // The path is NUL-terminated. O_NOFOLLOW_ANY protects every component.
    let fd = unsafe { libc::openat(at, path.as_ptr(), DIR_OPEN_FLAGS) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // A successful open returns a newly owned descriptor.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}

pub(super) fn fd_metadata(fd: BorrowedFd<'_>) -> io::Result<Metadata> {
    let mut stat = MaybeUninit::uninit();
    // The descriptor is valid and stat points to writable storage.
    let result = unsafe { libc::fstat(fd.as_raw_fd(), stat.as_mut_ptr()) };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    // fstat initializes the structure on success.
    Ok(unsafe { stat.assume_init() }.into())
}

pub(super) fn metadata_at(fd: BorrowedFd<'_>, name: &OsStr) -> io::Result<Metadata> {
    let name = CString::new(name.as_bytes())?;
    let mut stat = MaybeUninit::uninit();
    // The descriptor and C string are valid, and stat points to writable storage.
    let result = unsafe {
        libc::fstatat(
            fd.as_raw_fd(),
            name.as_ptr(),
            stat.as_mut_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    };
    if result < 0 {
        return Err(io::Error::last_os_error());
    }
    // fstatat initializes the structure on success.
    Ok(unsafe { stat.assume_init() }.into())
}

pub(super) fn root_metadata(path: &Path) -> io::Result<Metadata> {
    let parent = path.parent().zip(path.file_name());
    if let Some((parent, name)) = parent {
        metadata_at(open_dir(parent)?.as_fd(), name)
    } else {
        fd_metadata(open_dir(path)?.as_fd())
    }
}

pub(crate) fn is_dataless(metadata: &FileMetadata) -> bool {
    #[cfg(test)]
    if TEST_PLACEHOLDER.get() == Some((metadata.st_dev(), metadata.st_ino())) {
        return true;
    }
    metadata.st_flags() & DATALESS != 0
}

#[cfg(test)]
thread_local! {
    // Model a placeholder using fixture metadata, without involving a file provider.
    static TEST_PLACEHOLDER: std::cell::Cell<Option<(u64, u64)>> = const { std::cell::Cell::new(None) };
}

// sys/resource.h. Set the thread policy even if the embedding app opts
// into materialization globally.
const MATERIALIZE_DATALESS: i32 = 3;
const PROCESS_SCOPE: i32 = 0;
const THREAD_SCOPE: i32 = 1;
const MATERIALIZE_OFF: i32 = 1;

unsafe extern "C" {
    fn getiopolicy_np(iotype: i32, scope: i32) -> i32;
    fn setiopolicy_np(iotype: i32, scope: i32, policy: i32) -> i32;
}

pub(super) fn disable_materialization() -> io::Result<()> {
    disable_materialization_at(THREAD_SCOPE)
}

/// Use from a forked inspection child, before exec. The policy survives exec.
pub(crate) fn disable_child_materialization() -> io::Result<()> {
    disable_materialization_at(PROCESS_SCOPE)
}

fn disable_materialization_at(scope: i32) -> io::Result<()> {
    // The scope and policy are defined in sys/resource.h.
    if unsafe { setiopolicy_np(MATERIALIZE_DATALESS, scope, MATERIALIZE_OFF) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub(crate) struct MaterializationGuard {
    original: i32,
    // Only the thread that changed the policy may restore it.
    _thread_local: PhantomData<*mut ()>,
}

impl MaterializationGuard {
    pub fn new() -> io::Result<Self> {
        // The arguments select the calling thread's dataless-file policy.
        let original = unsafe { getiopolicy_np(MATERIALIZE_DATALESS, THREAD_SCOPE) };
        if original < 0 {
            return Err(io::Error::last_os_error());
        }
        disable_materialization()?;
        Ok(Self {
            original,
            _thread_local: PhantomData,
        })
    }
}

impl Drop for MaterializationGuard {
    fn drop(&mut self) {
        // The policy was read from this thread before the scan.
        unsafe { setiopolicy_np(MATERIALIZE_DATALESS, THREAD_SCOPE, self.original) };
    }
}

pub(super) fn performance_threads() -> usize {
    let mut cores: libc::c_uint = 0;
    let mut size = size_of::<libc::c_uint>();
    // sysctlbyname writes to cores and size. There is no input value.
    let result = unsafe {
        libc::sysctlbyname(
            c"hw.perflevel0.physicalcpu".as_ptr(),
            (&mut cores as *mut libc::c_uint).cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    if result == 0 && size == size_of::<libc::c_uint>() && cores != 0 {
        cores as usize
    } else {
        std::thread::available_parallelism().map_or(1, usize::from)
    }
}

pub(super) fn read_batch<'a>(fd: BorrowedFd<'_>, buffer: &'a mut [u8]) -> io::Result<Batch<'a>> {
    let mut attrs = libc::attrlist {
        bitmapcount: libc::ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: COMMON_METADATA | ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME,
        volattr: 0,
        dirattr: ATTR_DIR_MOUNTSTATUS | ATTR_DIR_ALLOCSIZE,
        fileattr: FILE_METADATA,
        forkattr: 0,
    };
    // attrs contains the requested bitmaps, and the byte slice is writable
    // for its full length. The syscall cannot retain either pointer.
    let count = unsafe {
        libc::getattrlistbulk(
            fd.as_raw_fd(),
            (&mut attrs as *mut libc::attrlist).cast(),
            buffer.as_mut_ptr().cast(),
            buffer.len(),
            0,
        )
    };
    if count < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(Batch {
        remaining: count as usize,
        bytes: buffer,
    })
}

pub(super) struct Batch<'a> {
    remaining: usize,
    bytes: &'a [u8],
}

pub(super) struct Record<'a> {
    pub name: &'a OsStr,
    pub kind: NodeKind,
    pub metadata: io::Result<Option<Metadata>>,
}

impl Batch<'_> {
    pub fn is_empty(&self) -> bool {
        self.remaining == 0
    }
}

impl<'a> Iterator for Batch<'a> {
    type Item = io::Result<Record<'a>>;

    fn next(&mut self) -> Option<Self::Item> {
        if self.remaining == 0 {
            return None;
        }
        let Some((record, rest)) = split_record(self.bytes) else {
            self.remaining = 0;
            return Some(Err(invalid_record()));
        };
        self.bytes = rest;
        self.remaining -= 1;
        Some(decode(record).ok_or_else(invalid_record))
    }
}

fn invalid_record() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid getattrlistbulk record")
}

fn split_record(bytes: &[u8]) -> Option<(&[u8], &[u8])> {
    let length = u32::from_ne_bytes(bytes.first_chunk::<4>().copied()?) as usize;
    if length < 24 || length % 8 != 0 {
        return None;
    }
    bytes.split_at_checked(length)
}

// Apple's getattrlistbulk(2) record format packs only the returned attributes,
// in bitmap order, with the returned bitmaps and the error field first.
fn decode(record: &[u8]) -> Option<Record<'_>> {
    let mut fields = &record[4..];
    let common = u32::from_ne_bytes(take(&mut fields)?);
    let _volume = take::<4>(&mut fields)?;
    let dir = u32::from_ne_bytes(take(&mut fields)?);
    let file = u32::from_ne_bytes(take(&mut fields)?);
    let _fork = take::<4>(&mut fields)?;
    let error = u32::from_ne_bytes(take_if(&mut fields, common, ATTR_CMN_ERROR)?);
    if common & ATTR_CMN_NAME == 0 {
        return None;
    }
    let reference = record.len() - fields.len();
    let offset = i32::from_ne_bytes(take(&mut fields)?);
    let length = u32::from_ne_bytes(take(&mut fields)?) as usize;
    let name_start = reference.checked_add_signed(offset as isize)?;
    let name = record
        .get(name_start..name_start.checked_add(length)?)?
        .strip_suffix(&[0])?;
    if name.is_empty() || name == b"." || name == b".." || name.contains(&b'/') || name.contains(&0)
    {
        return None;
    }
    let name = OsStr::from_bytes(name);
    let device = i32::from_ne_bytes(take_if(&mut fields, common, ATTR_CMN_DEVID)?);
    let kind = match u32::from_ne_bytes(take_if(&mut fields, common, ATTR_CMN_OBJTYPE)?) {
        1 => NodeKind::File,      // VREG
        2 => NodeKind::Directory, // VDIR
        5 => NodeKind::Symlink,   // VLNK
        _ => NodeKind::Other,
    };
    if error != 0 {
        return Some(Record {
            name,
            kind,
            metadata: Err(io::Error::from_raw_os_error(error as i32)),
        });
    }
    let mtime = if common & ATTR_CMN_MODTIME != 0 {
        let seconds = i64::from_ne_bytes(take(&mut fields)?);
        let _nanos = take::<8>(&mut fields)?;
        seconds
    } else {
        0
    };
    let flags = u32::from_ne_bytes(take_if(&mut fields, common, ATTR_CMN_FLAGS)?);
    let inode = u64::from_ne_bytes(take_if(&mut fields, common, ATTR_CMN_FILEID)?);
    let mount_point = u32::from_ne_bytes(take_if(&mut fields, dir, ATTR_DIR_MOUNTSTATUS)?)
        & libc::DIR_MNTSTATUS_MNTPOINT
        != 0;
    let dir_alloc = i64::from_ne_bytes(take_if(&mut fields, dir, ATTR_DIR_ALLOCSIZE)?);
    let links = u32::from_ne_bytes(take_if(&mut fields, file, ATTR_FILE_LINKCOUNT)?);
    let file_alloc = i64::from_ne_bytes(take_if(&mut fields, file, ATTR_FILE_ALLOCSIZE)?);
    let data_length = i64::from_ne_bytes(take_if(&mut fields, file, ATTR_FILE_DATALENGTH)?);
    let complete = common & COMMON_METADATA == COMMON_METADATA
        && (kind != NodeKind::File || file & FILE_METADATA == FILE_METADATA);
    Some(Record {
        name,
        kind,
        metadata: Ok(complete.then_some(Metadata {
            identity: Identity { inode, device },
            kind,
            mtime,
            flags,
            alloc_bytes: if kind == NodeKind::Directory {
                dir_alloc.max(0) as u64
            } else {
                file_alloc.max(0) as u64
            },
            apparent_bytes: data_length.max(0) as u64,
            links,
            mount_point,
        })),
    })
}

fn take<const N: usize>(bytes: &mut &[u8]) -> Option<[u8; N]> {
    let (field, rest) = bytes.split_first_chunk::<N>()?;
    *bytes = rest;
    Some(*field)
}

fn take_if<const N: usize>(bytes: &mut &[u8], bits: u32, attr: u32) -> Option<[u8; N]> {
    if bits & attr != 0 {
        take(bytes)
    } else {
        Some([0; N])
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::recommend::{
        GitSafety, RecommendationOptions, RecommendationState, RevalidationError, explain_path,
        recommendations,
    };
    use crate::rules::RuleSet;
    use crate::scan::{ScanOptions, scan};
    use std::fs;
    use std::os::unix::process::CommandExt;
    use std::process::Command;

    fn mark_placeholder(path: &Path) {
        let metadata = fs::symlink_metadata(path).unwrap();
        TEST_PLACEHOLDER.set(Some((metadata.st_dev(), metadata.st_ino())));
    }

    #[test]
    fn placeholders_cannot_supply_package_build_evidence() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let dist = home.join("project/dist");
        fs::create_dir_all(&dist).unwrap();
        let bundle = dist.join("bundle.js");
        fs::write(&bundle, "build output").unwrap();
        let manifest = home.join("project/package.json");
        fs::write(&manifest, r#"{"scripts":{"build":"tool build"}}"#).unwrap();
        let rules_dir = home.join("rules");
        fs::create_dir(&rules_dir).unwrap();
        let custom_rule = rules_dir.join("js-dist.toml");
        let source = include_str!("../../../../rules/builtin/js-dist.toml")
            .replace("requires_idle_days = 7", "requires_idle_days = 0");
        // Test both the built-in sentinel and a custom rule that reads
        // package.json without a separate parent_has condition.
        let options = RecommendationOptions::new(&home);
        let tree = scan(std::slice::from_ref(&home), ScanOptions::default()).unwrap();
        for sentinel in [
            r#"match.parent_has = ["package.json"]"#,
            r#"match.parent_has = ["package.*"]"#,
            "",
        ] {
            fs::write(
                &custom_rule,
                source.replace(r#"match.parent_has = ["package.json"]"#, sentinel),
            )
            .unwrap();
            let rules = RuleSet::load_from(&rules_dir);
            assert!(rules.issues().is_empty(), "{:?}", rules.issues());
            let snapshot = recommendations(&tree, &rules, &options);
            let item = &snapshot.items()[0];
            assert_eq!(item.path, dist);
            assert!(snapshot.revalidate(item.id, true, &rules).is_ok());

            mark_placeholder(&manifest);
            assert!(
                explain_path(&dist, &rules, &options)
                    .recommendation
                    .is_none()
            );
            assert!(recommendations(&tree, &rules, &options).items().is_empty());
            assert!(matches!(
                snapshot.revalidate(item.id, true, &rules),
                Err(RevalidationError::Changed(_))
            ));
            TEST_PLACEHOLDER.set(None);
        }

        let rules = RuleSet::load_from(&rules_dir);
        mark_placeholder(&bundle);
        let explanation = explain_path(&dist, &rules, &options);
        assert_eq!(
            explanation.recommendation.unwrap().state,
            RecommendationState::Locked
        );
        assert!(
            explanation
                .reasons
                .iter()
                .any(|reason| reason.contains("cloud placeholder"))
        );

        let git = home.join("project/.git");
        fs::write(&git, "gitdir: /nonexistent").unwrap();
        mark_placeholder(&git);
        let item = explain_path(&dist, &rules, &options)
            .recommendation
            .unwrap();
        assert_eq!(item.git, GitSafety::Unknown);
        assert!(
            item.reasons
                .iter()
                .any(|reason| reason.contains("Git metadata is a cloud placeholder"))
        );

        mark_placeholder(&custom_rule);
        let rules = RuleSet::load_from(&rules_dir);
        assert_eq!(rules.issues().len(), 1);
        assert!(rules.issues()[0].message.contains("cloud placeholder"));
    }

    #[test]
    fn materialization_policy_is_restored_and_survives_exec() {
        const ON: i32 = 2;
        const CHILD: &str = "HEFT_TEST_MATERIALIZATION_POLICY";
        if let Ok(expected) = std::env::var(CHILD) {
            // This subprocess observes the process policy after exec.
            let actual = unsafe { getiopolicy_np(MATERIALIZE_DATALESS, PROCESS_SCOPE) };
            assert_eq!(actual, expected.parse::<i32>().unwrap());
            return;
        }

        let process_policy = unsafe { getiopolicy_np(MATERIALIZE_DATALESS, PROCESS_SCOPE) };
        let original = unsafe { getiopolicy_np(MATERIALIZE_DATALESS, THREAD_SCOPE) };
        assert_eq!(
            unsafe { setiopolicy_np(MATERIALIZE_DATALESS, THREAD_SCOPE, ON) },
            0
        );
        {
            let _guard = MaterializationGuard::new().unwrap();
            assert_eq!(
                unsafe { getiopolicy_np(MATERIALIZE_DATALESS, THREAD_SCOPE) },
                MATERIALIZE_OFF
            );
        }
        assert_eq!(
            unsafe { getiopolicy_np(MATERIALIZE_DATALESS, THREAD_SCOPE) },
            ON
        );
        assert_eq!(
            unsafe { setiopolicy_np(MATERIALIZE_DATALESS, THREAD_SCOPE, original) },
            0
        );

        for expected in [ON, MATERIALIZE_OFF] {
            let mut command = Command::new(std::env::current_exe().unwrap());
            command
                .args([
                    "--exact",
                    "scan::darwin::tests::materialization_policy_is_restored_and_survives_exec",
                ])
                .env(CHILD, expected.to_string());
            // Opt in inside each child so the test never edits the parent process policy.
            unsafe {
                command.pre_exec(|| {
                    if setiopolicy_np(MATERIALIZE_DATALESS, PROCESS_SCOPE, ON) < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    Ok(())
                });
                if expected == MATERIALIZE_OFF {
                    command.pre_exec(disable_child_materialization);
                }
            }
            let output = command.output().unwrap();
            assert!(
                output.status.success(),
                "{}",
                String::from_utf8_lossy(&output.stdout)
            );
            // An incorrect test filter must not silently pass.
            assert!(String::from_utf8_lossy(&output.stdout).contains("1 passed"));
        }
        assert_eq!(
            unsafe { getiopolicy_np(MATERIALIZE_DATALESS, PROCESS_SCOPE) },
            process_policy
        );
    }
}
