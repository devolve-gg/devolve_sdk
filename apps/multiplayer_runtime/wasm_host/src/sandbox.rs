//! Native containment for the Wasmtime child. The Dart parent owns all network
//! connections. The host needs only the inherited IPC streams and anonymous
//! memory for Wasmtime's JIT, stacks, signal handlers and allocator.

#[cfg(not(target_os = "linux"))]
pub const PROFILE: &str = "development";

#[cfg(not(target_os = "linux"))]
pub fn install() -> std::io::Result<()> {
    Ok(())
}

#[cfg(target_os = "linux")]
pub const PROFILE: &str = "linux-seccomp-v1";

#[cfg(target_os = "linux")]
pub fn install() -> std::io::Result<()> {
    use libc::*;
    use std::io;

    #[cfg(target_arch = "x86_64")]
    const ARCH: u32 = 0xc000003e; // AUDIT_ARCH_X86_64
    #[cfg(all(target_arch = "aarch64", target_endian = "little"))]
    const ARCH: u32 = 0xc00000b7; // AUDIT_ARCH_AARCH64
    #[cfg(not(any(
        target_arch = "x86_64",
        all(target_arch = "aarch64", target_endian = "little")
    )))]
    compile_error!("The Linux worker requires a supported seccomp architecture");

    fn statement(code: u32, k: u32) -> sock_filter {
        sock_filter {
            code: code as u16,
            jt: 0,
            jf: 0,
            k,
        }
    }

    // Check the ABI before interpreting syscall numbers. Exact matches also
    // exclude x32. All unlisted syscalls, including future ones, get EPERM.
    let load = BPF_LD | BPF_W | BPF_ABS;
    let equal = BPF_JMP | BPF_JEQ | BPF_K;
    let ret = BPF_RET | BPF_K;
    let mut filter = vec![
        statement(load, std::mem::offset_of!(seccomp_data, arch) as u32),
        sock_filter {
            jt: 1,
            ..statement(equal, ARCH)
        },
        statement(ret, SECCOMP_RET_KILL_PROCESS),
        statement(load, std::mem::offset_of!(seccomp_data, nr) as u32),
    ];
    for number in [
        SYS_read,
        SYS_write,
        SYS_writev,
        SYS_close,
        SYS_brk,
        SYS_mmap,
        SYS_mprotect,
        SYS_munmap,
        SYS_mremap,
        SYS_madvise,
        // Wasmtime flushes the ARM instruction pipeline after publishing JIT code.
        #[cfg(target_arch = "aarch64")]
        SYS_membarrier,
        SYS_rt_sigaction,
        SYS_rt_sigprocmask,
        SYS_rt_sigreturn,
        SYS_sigaltstack,
        SYS_clock_gettime,
        SYS_getrandom,
        SYS_getpid,
        SYS_gettid,
        SYS_futex,
        SYS_sched_yield,
        SYS_exit,
        SYS_exit_group,
    ] {
        filter.push(sock_filter {
            jf: 1,
            ..statement(equal, number as u32)
        });
        filter.push(statement(ret, SECCOMP_RET_ALLOW));
    }
    filter.push(statement(ret, SECCOMP_RET_ERRNO | EPERM as u32));
    let program = sock_fprog {
        len: filter.len() as u16,
        filter: filter.as_mut_ptr(),
    };

    // SAFETY: the host starts single threaded and owns its file descriptors.
    // Only stdio survives. The filter and the program live for the entire
    // syscall. The kernel copies them before returning. TSYNC must return
    // exactly zero (a positive thread ID signals a synchronization failure).
    unsafe {
        if prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0
            || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0
            || syscall(SYS_close_range, 3u32, u32::MAX, 0u32) != 0
        {
            return Err(io::Error::last_os_error());
        }
        match syscall(
            SYS_seccomp,
            SECCOMP_SET_MODE_FILTER,
            SECCOMP_FILTER_FLAG_TSYNC,
            &program,
        ) {
            0 => Ok(()),
            -1 => Err(io::Error::last_os_error()),
            _ => Err(io::Error::other("could not restrict all host threads")),
        }
    }
}
