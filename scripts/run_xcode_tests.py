#!/usr/bin/env python3
"""Run xcodebuild with bounded execution and reviewable timeout evidence."""

from __future__ import annotations

import argparse
import codecs
import ctypes
from dataclasses import dataclass, field, replace
import errno
import fcntl
import hashlib
import hmac
import json
from pathlib import Path
import os
import plistlib
import re
import secrets
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from typing import Callable, Iterable, TextIO, TypeVar, cast


DIRECT_SOCKET_TYPE = socket.socket
FINAL_TEST_MARKERS = (
    re.compile(
        r"Test Suite 'All tests' passed[^\n]*\n\s*Executed [1-9][0-9]* tests, with 0 failures"
    ),
)
POST_TEST_TIMEOUT = 124
TEST_EXECUTION_TIMEOUT = 125
EVIDENCE_FAILURE = 126
PRETEST_INFRASTRUCTURE_FAILURE = 127
TEST_START_MARKERS = (
    re.compile(r"Test Suite '[^']+' started"),
    re.compile(r"Test Case '[^']+' started"),
    re.compile(r"◇ Test run started\."),
)
LAUNCH_INFRASTRUCTURE_MARKERS = (
    "Failed to launch app with identifier",
    "Failed to launch test runner",
    "NSMachErrorDomain Code=-308",
    "(ipc/mig) server died",
    "Lost connection to testmanagerd",
)
SIMULATOR_DESTINATION_KEYS = frozenset({"platform", "name", "id", "OS", "arch"})
SIMULATOR_ARCHITECTURES = frozenset({"arm64", "x86_64"})
CLEANUP_RESERVE_SECONDS = 2.0
TIMEOUT_EVIDENCE_SECONDS = 0.25
EVIDENCE_WRITE_SECONDS = 1.0
EVIDENCE_WRITER_CLEANUP_SECONDS = 0.05
DESCENDANT_POLL_SECONDS = 0.001
PEER_IDENTITY_COMPLETION_RESERVE_SECONDS = 0.05
DESCENDANT_QUIESCENCE_SECONDS = 0.02
DIRECT_PARENT_POLL_SECONDS = 0.05
ATTEMPT_OUTPUT_CHUNK_BYTES = 64 * 1024
CONTAINMENT_HANDSHAKE_SECONDS = 4.0
# Hosted run 34200493931: 4 consecutive handshake timeouts over ~115s wall
# (07:49:53 preflight bootout+absence, 07:50:18 diagnostic, 07:51:04 marker
# census, 07:51:17 infra) after 474-test suite in 213s + ~4.5min build.
# Local handshake is 0.07-0.09s; hosted needs >8s (>100x) under CPU/libproc
# starvation. 30s keeps hostile bounded while giving slow hosts 375x margin.
DIRECT_WRAPPER_HANDSHAKE_SECONDS = 30.0
# Hosted run 34212707278 (commit fb3191b): python 479-ok green, preflight
# fails `direct process identity deadline expired; direct process cleanup
# incomplete` (exit 127). Peer-identity READ itself (proc_pidinfo /
# LOCAL_PEERTOKEN / task_info via stable_darwin_process_identity /
# marked_darwin_process_identity / accept_direct_peer) starves under
# CPU/libproc load after suite+build. Local reads are ms; hosted needs
# >1.5-4s. 30s aligns identity reads with handshake slow-host reality
# (same 375x margin, hostile still bounded); all pid/version/euid
# comparisons and forgery codes unchanged. Retry already via drain outer
# loop + await_* inner loops with progress (bounded_wait/sleep), not one
# long block for transient None; outer deadline_call still bounds a
# single blocking syscall. DIRECT_MARKER_CENSUS (0.5s) deliberately kept:
# monitor path swallows census timeout and must not delay target start.
DIRECT_IDENTITY_READ_SECONDS = 30.0
LAUNCHCTL_PROCESS_CLEANUP_SECONDS = 2.0
LAUNCHCTL_AUTHENTICATION_SECONDS = DIRECT_WRAPPER_HANDSHAKE_SECONDS
LAUNCHCTL_RETRY_SECONDS = 1.0
LAUNCHCTL_BOOTOUT_SECONDS = 1.5
CONTAINMENT_SIGNAL_RESERVE_SECONDS = 0.75
COALITION_MEMBER_DETAIL_LIMIT = 4
COALITION_VACANCY_WAIT_SECONDS = 0.5
CONTAINMENT_DRAIN_RESERVE_SECONDS = (
    2 * CONTAINMENT_SIGNAL_RESERVE_SECONDS + DESCENDANT_QUIESCENCE_SECONDS
)
CONTAINMENT_BOOTOUT_RESERVE_SECONDS = (
    LAUNCHCTL_AUTHENTICATION_SECONDS + LAUNCHCTL_BOOTOUT_SECONDS
)
CONTAINMENT_BOOTOUT_CLEANUP_RESERVE_SECONDS = LAUNCHCTL_PROCESS_CLEANUP_SECONDS
CONTAINMENT_ABSENCE_RESERVE_SECONDS = (
    LAUNCHCTL_AUTHENTICATION_SECONDS
    + LAUNCHCTL_RETRY_SECONDS
    + LAUNCHCTL_PROCESS_CLEANUP_SECONDS
)
CONTAINED_JOB_CLEANUP_SECONDS = (
    CONTAINMENT_SIGNAL_RESERVE_SECONDS
    + CONTAINMENT_DRAIN_RESERVE_SECONDS
    + CONTAINMENT_BOOTOUT_RESERVE_SECONDS
    + CONTAINMENT_BOOTOUT_CLEANUP_RESERVE_SECONDS
    + CONTAINMENT_ABSENCE_RESERVE_SECONDS
)
LIFECYCLE_BOOTSTRAP_SECONDS = 10.0
LIFECYCLE_CLEANUP_SECONDS = CONTAINED_JOB_CLEANUP_SECONDS
# One bootout by label after a failed cleanup, with its process cleanup.
CONTAINMENT_LABEL_BOOTOUT_SECONDS = (
    CONTAINMENT_BOOTOUT_RESERVE_SECONDS + CONTAINMENT_BOOTOUT_CLEANUP_RESERVE_SECONDS
)
DIRECT_CHANNEL_KEY_BYTES = 32
DIRECT_CHANNEL_LIMIT_BYTES = 64 * 1024
DIRECT_CHANNEL_WORK_PER_PUMP = 128
DIRECT_WRAPPER_REAP_SECONDS = 0.5
LAUNCHCTL_WRAPPER_REAP_SECONDS = 0.2
CONTAINED_CHILD_ARGUMENT = "--contained-child"
DIRECT_CHILD_ARGUMENT = "--direct-child"
EVIDENCE_WRITER_ARGUMENT = "--evidence-writer"
ATOMIC_WRITER_ARGUMENT = "--atomic-writer"
LAUNCHCTL = "/bin/launchctl"
LAUNCHD_EXIT_TIMEOUT_SECONDS = 1
# Contained targets must not hand work to launchd, which would run it outside
# the coalition that cleanup kills. A sandboxed process cannot apply another
# profile, so /usr/bin/sandbox-exec (SwiftPM manifests and plugins) execs
# without this one and applies its own. launchd refuses submissions from that
# sandboxed child unless its own profile grants unsandboxed exec again.
LAUNCHD_DELEGATION_SANDBOX = (
    b"(version 1)(allow default)(deny job-creation)"
    b'(allow process-exec (literal "/usr/bin/sandbox-exec") (with no-sandbox))'
)
PROCESS_PATH_BUFFER_BYTES = 4096
PROCESS_ARGUMENTS_LIMIT_BYTES = 2 * 1024 * 1024
DIRECT_MARKER_CENSUS_SECONDS = 0.5
DIRECT_JOB_ENVIRONMENT = "POMODOROUGH_DIRECT_JOB"
CTL_KERN = 1
KERN_PROCARGS2 = 49
PROC_PIDTBSDINFO = 3
PROC_PIDT_SHORTBSDINFO = 13
PROC_PIDUNIQIDENTIFIERINFO = 17
PROC_PIDCOALITIONINFO = 20
RUSAGE_INFO_V0 = 0
TASK_AUDIT_TOKEN = 15
TASK_AUDIT_TOKEN_COUNT = 8
SOL_LOCAL = 0
LOCAL_PEERTOKEN = 0x006
DARWIN_PEER_IDENTITY_SAMPLES = 3
COALITION_TYPE_RESOURCE = 0
PT_TRACE_ME = 0
PT_CONTINUE = 7
LIBSYSTEM = ctypes.CDLL(None, use_errno=True)
LIBPROC = ctypes.CDLL("/usr/lib/libproc.dylib") if sys.platform == "darwin" else None
LIBSANDBOX = (
    ctypes.CDLL("/usr/lib/libsandbox.1.dylib") if sys.platform == "darwin" else None
)
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004
RENAME_NOFOLLOW_ANY = 0x00000010
if sys.platform == "darwin":
    LIBSYSTEM.renameatx_np.argtypes = (
        ctypes.c_int,
        ctypes.c_char_p,
        ctypes.c_int,
        ctypes.c_char_p,
        ctypes.c_uint,
    )
    LIBSYSTEM.renameatx_np.restype = ctypes.c_int


class ProcBSDInfo(ctypes.Structure):
    _fields_ = [
        ("pbi_flags", ctypes.c_uint32),
        ("pbi_status", ctypes.c_uint32),
        ("pbi_xstatus", ctypes.c_uint32),
        ("pbi_pid", ctypes.c_uint32),
        ("pbi_ppid", ctypes.c_uint32),
        ("pbi_ids", ctypes.c_uint32 * 7),
        ("pbi_comm", ctypes.c_char * 16),
        ("pbi_name", ctypes.c_char * 32),
        ("pbi_nfiles", ctypes.c_uint32),
        ("pbi_pgid", ctypes.c_uint32),
        ("pbi_pjobc", ctypes.c_uint32),
        ("e_tdev", ctypes.c_uint32),
        ("e_tpgid", ctypes.c_uint32),
        ("pbi_nice", ctypes.c_int32),
        ("pbi_start_tvsec", ctypes.c_uint64),
        ("pbi_start_tvusec", ctypes.c_uint64),
    ]


class ProcShortBSDInfo(ctypes.Structure):
    _fields_ = [
        ("pbsi_pid", ctypes.c_uint32),
        ("pbsi_ppid", ctypes.c_uint32),
        ("pbsi_pgid", ctypes.c_uint32),
        ("pbsi_status", ctypes.c_uint32),
        ("pbsi_comm", ctypes.c_char * 16),
        ("pbsi_flags", ctypes.c_uint32),
        ("pbsi_uid", ctypes.c_uint32),
        ("pbsi_gid", ctypes.c_uint32),
        ("pbsi_ruid", ctypes.c_uint32),
        ("pbsi_rgid", ctypes.c_uint32),
        ("pbsi_svuid", ctypes.c_uint32),
        ("pbsi_svgid", ctypes.c_uint32),
        ("pbsi_rfu", ctypes.c_uint32),
    ]


class AuditToken(ctypes.Structure):
    _fields_ = [("values", ctypes.c_uint32 * 8)]


class RusageInfoV0(ctypes.Structure):
    _fields_ = [
        ("ri_uuid", ctypes.c_uint8 * 16),
        ("ri_user_time", ctypes.c_uint64),
        ("ri_system_time", ctypes.c_uint64),
        ("ri_pkg_idle_wkups", ctypes.c_uint64),
        ("ri_interrupt_wkups", ctypes.c_uint64),
        ("ri_pageins", ctypes.c_uint64),
        ("ri_wired_size", ctypes.c_uint64),
        ("ri_resident_size", ctypes.c_uint64),
        ("ri_phys_footprint", ctypes.c_uint64),
        ("ri_proc_start_abstime", ctypes.c_uint64),
        ("ri_proc_exit_abstime", ctypes.c_uint64),
    ]


class MachTimebaseInfo(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


class ProcUniqueIdentifierInfo(ctypes.Structure):
    _fields_ = [
        ("p_uuid", ctypes.c_uint8 * 16),
        ("p_uniqueid", ctypes.c_uint64),
        ("p_puniqueid", ctypes.c_uint64),
        ("p_idversion", ctypes.c_int32),
        ("p_orig_ppidversion", ctypes.c_int32),
        ("p_reserve3", ctypes.c_uint64),
        ("p_reserve4", ctypes.c_uint64),
    ]


class ProcCoalitionInfo(ctypes.Structure):
    _fields_ = [
        ("coalition_id", ctypes.c_uint64 * 2),
        ("reserved1", ctypes.c_uint64),
        ("reserved2", ctypes.c_uint64),
        ("reserved3", ctypes.c_uint64),
    ]


if LIBPROC is not None:
    LIBSYSTEM.ptrace.argtypes = [
        ctypes.c_int,
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.c_int,
    ]
    LIBSYSTEM.ptrace.restype = ctypes.c_int
    LIBPROC.proc_pidinfo.argtypes = [
        ctypes.c_int,
        ctypes.c_int,
        ctypes.c_uint64,
        ctypes.c_void_p,
        ctypes.c_int,
    ]
    LIBPROC.proc_pidinfo.restype = ctypes.c_int
    LIBPROC.proc_pid_rusage.argtypes = [
        ctypes.c_int,
        ctypes.c_int,
        ctypes.POINTER(RusageInfoV0),
    ]
    LIBPROC.proc_pid_rusage.restype = ctypes.c_int
    LIBSYSTEM.mach_timebase_info.argtypes = [ctypes.POINTER(MachTimebaseInfo)]
    LIBSYSTEM.mach_timebase_info.restype = ctypes.c_int
    LIBPROC.proc_signal_with_audittoken.argtypes = [
        ctypes.POINTER(AuditToken),
        ctypes.c_int,
    ]
    LIBPROC.proc_signal_with_audittoken.restype = ctypes.c_int
    LIBPROC.proc_listallpids.argtypes = [ctypes.c_void_p, ctypes.c_int]
    LIBPROC.proc_listallpids.restype = ctypes.c_int
    LIBPROC.proc_listchildpids.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
    LIBPROC.proc_listchildpids.restype = ctypes.c_int
    LIBPROC.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
    LIBPROC.proc_pidpath.restype = ctypes.c_int
    LIBSYSTEM.mach_task_self.argtypes = []
    LIBSYSTEM.mach_task_self.restype = ctypes.c_uint32
    LIBSYSTEM.task_name_for_pid.argtypes = [
        ctypes.c_uint32,
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_uint32),
    ]
    LIBSYSTEM.task_name_for_pid.restype = ctypes.c_int
    LIBSYSTEM.task_info.argtypes = [
        ctypes.c_uint32,
        ctypes.c_int,
        ctypes.POINTER(ctypes.c_int),
        ctypes.POINTER(ctypes.c_uint32),
    ]
    LIBSYSTEM.task_info.restype = ctypes.c_int
    LIBSYSTEM.mach_port_deallocate.argtypes = [ctypes.c_uint32, ctypes.c_uint32]
    LIBSYSTEM.mach_port_deallocate.restype = ctypes.c_int
    LIBSYSTEM.sysctl.argtypes = [
        ctypes.POINTER(ctypes.c_int),
        ctypes.c_uint,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
        ctypes.c_void_p,
        ctypes.c_size_t,
    ]
    LIBSYSTEM.sysctl.restype = ctypes.c_int

if LIBSANDBOX is not None:
    LIBSANDBOX.sandbox_init.argtypes = [
        ctypes.c_char_p,
        ctypes.c_uint64,
        ctypes.POINTER(ctypes.c_char_p),
    ]
    LIBSANDBOX.sandbox_init.restype = ctypes.c_int
    LIBSANDBOX.sandbox_free_error.argtypes = [ctypes.c_char_p]
    LIBSANDBOX.sandbox_free_error.restype = None


class SimulatorLifecycleError(RuntimeError):
    pass


class OperationDeadlineExpired(SimulatorLifecycleError):
    pass


class DirectHandshakeTimeout(SimulatorLifecycleError):
    """The direct wrapper sent no identity in time.

    Hosted run 40834751768 failed here with no lifecycle record, so the
    wrapper's state at the deadline travels with the error to the caller
    that knows the lifecycle label.
    """

    def __init__(self, lifecycle: str) -> None:
        super().__init__("direct wrapper handshake timeout")
        self.lifecycle = lifecycle


class RunnerTerminated(BaseException):
    """SIGTERM reached the runner.

    It unwinds like an interrupt, so the failure paths clean up the running
    contained job before the runner exits.
    """

    def __init__(self, signal_number: int) -> None:
        super().__init__(f"runner received {signal.Signals(signal_number).name}")
        self.signal_number = signal_number


DeadlineResult = TypeVar("DeadlineResult")
DESCRIPTOR_CLOSE_LOCK = threading.RLock()
# Hosted run 34204502227: preflight dies because EVERY launchd operation
# starves under load (marker census, process identity, child census,
# launchctl timeout cleanup, handshake absence-confirmation). Preflight
# readiness (simctl list/boot/bootstatus/listapps) contains nothing of ours
# yet, so it must not pay for launchd containment. This table proves
# absence from our own spawns (Popen poll + active launchd labels), never
# via launchctl, so a starved launchd cannot block the proof.
_TRACKED_CHILDREN_LOCK = threading.Lock()
_TRACKED_DIRECT_CHILDREN: dict[int, subprocess.Popen[bytes]] = {}
_TRACKED_CONTAINED_JOBS: dict[str, LaunchdJob] = {}


def track_direct_child(process: subprocess.Popen[bytes]) -> None:
    with _TRACKED_CHILDREN_LOCK:
        _TRACKED_DIRECT_CHILDREN[id(process)] = process


def untrack_direct_child(process: subprocess.Popen[bytes]) -> None:
    with _TRACKED_CHILDREN_LOCK:
        _TRACKED_DIRECT_CHILDREN.pop(id(process), None)


def track_contained_job(job: LaunchdJob) -> None:
    with _TRACKED_CHILDREN_LOCK:
        _TRACKED_CONTAINED_JOBS[job.label] = job


def untrack_contained_job(job: LaunchdJob) -> None:
    with _TRACKED_CHILDREN_LOCK:
        _TRACKED_CONTAINED_JOBS.pop(job.label, None)


def tracked_children_live() -> bool:
    with _TRACKED_CHILDREN_LOCK:
        if _TRACKED_CONTAINED_JOBS:
            return True
        processes = list(_TRACKED_DIRECT_CHILDREN.values())
    live = False
    for process in processes:
        try:
            exited = process.poll() is not None
        except BaseException:
            exited = False
        if exited:
            untrack_direct_child(process)
        else:
            live = True
    return live


@dataclass
class TerminationState:
    signal_number: int | None = None
    deferral_depth: int = 0


TERMINATION = TerminationState()


def request_termination(signal_number: int, frame: object) -> None:
    # Only the first request raises. A repeat must not interrupt the cleanup
    # that the first one started.
    first_request = TERMINATION.signal_number is None
    TERMINATION.signal_number = signal_number
    if first_request and not TERMINATION.deferral_depth:
        raise RunnerTerminated(signal_number)


def raise_requested_termination() -> None:
    # Raises a request that arrived during deferred cleanup, or one that a
    # broad handler recorded as an error. A termination that is already
    # being handled is left to unwind on its own.
    signal_number = TERMINATION.signal_number
    if signal_number is None or TERMINATION.deferral_depth:
        return
    if isinstance(sys.exception(), RunnerTerminated):
        return
    raise RunnerTerminated(signal_number)


class TerminationDeferred:
    """Lets containment cleanup finish before a SIGTERM is raised.

    A cleanup cut short could remove a root whose label is still loaded, or
    record the interrupt as a cleanup error and continue. The request is
    raised when the outermost deferred block exits without its own error.
    """

    def __enter__(self) -> None:
        TERMINATION.deferral_depth += 1

    def __exit__(self, error_type: object, error: object, traceback: object) -> None:
        TERMINATION.deferral_depth -= 1
        if error is None:
            raise_requested_termination()


@dataclass
class DescriptorCloseState:
    descriptor: int
    identity: tuple[int, int, int, int] | None = None
    identity_captured: bool = False
    closed: bool = False
    uncertain: bool = False
    creation_identity: tuple[int, int, int, int] | None = None


def descriptor_identity(descriptor: int) -> tuple[int, int, int, int] | None:
    try:
        status = os.fstat(descriptor)
    except OSError as error:
        if error.errno == errno.EBADF:
            return None
        raise
    return (status.st_dev, status.st_ino, stat.S_IFMT(status.st_mode), status.st_rdev)


def descriptor_close_completed(
    descriptor: int, identity: tuple[int, int, int, int]
) -> bool:
    return descriptor_identity(descriptor) != identity


def snapshot_creation_identity(descriptor: int) -> tuple[int, int, int, int] | None:
    try:
        return descriptor_identity(descriptor)
    except BaseException:
        return None


def descriptor_number_closed(descriptor: int) -> bool:
    try:
        return descriptor_identity(descriptor) is None
    except BaseException:
        return False


def close_error_reports_ebadf(error: BaseException) -> bool:
    return isinstance(error, OSError) and error.errno == errno.EBADF


def descriptor_close_required(state: DescriptorCloseState) -> bool:
    identity = descriptor_identity(state.descriptor)
    if not state.identity_captured:
        if (
            state.creation_identity is not None
            and identity != state.creation_identity
        ):
            if identity is None:
                state.uncertain = True
                return True
            state.closed = True
            state.uncertain = False
            return False
        state.identity = identity
        state.identity_captured = True
        state.uncertain = False
        return True
    if state.identity is None:
        if identity is None:
            state.closed = True
            state.uncertain = False
            return False
        state.identity = identity
        state.uncertain = False
        return True
    if identity != state.identity:
        state.closed = True
        state.uncertain = False
        return False
    state.uncertain = False
    return True


def record_descriptor_close_error(
    state: DescriptorCloseState, primary_error: BaseException
) -> None:
    if close_error_reports_ebadf(primary_error):
        state.closed = True
        state.uncertain = False
        return
    if state.identity is None:
        state.uncertain = True
        return
    try:
        completed = descriptor_close_completed(state.descriptor, state.identity)
        still_present = (
            descriptor_identity(state.descriptor) is not None if completed else True
        )
    except BaseException as state_error:
        state.uncertain = True
        append_secondary_error(
            primary_error, "descriptor close state check failed", state_error
        )
        return
    if completed and not still_present:
        state.uncertain = True
        return
    state.closed = completed
    state.uncertain = False


def close_descriptor_transition(
    descriptor: int,
    disarm: Callable[[], None],
    state: DescriptorCloseState | None = None,
) -> None:
    close_state = state or DescriptorCloseState(descriptor)
    previous_trace = sys.gettrace()
    sys.settrace(None)
    try:
        if close_state.closed or not descriptor_close_required(close_state):
            disarm()
            return
        try:
            os.close(descriptor)
        except BaseException as primary_error:
            record_descriptor_close_error(close_state, primary_error)
            if close_state.closed:
                try:
                    disarm()
                except BaseException as state_error:
                    append_secondary_error(
                        primary_error,
                        "descriptor close ownership disarm failed",
                        state_error,
                    )
            raise
        close_state.closed = True
        close_state.uncertain = False
        disarm()
    finally:
        sys.settrace(previous_trace)


class _AcquiredDescriptorMeta(type(ctypes.c_int)):
    # ctypes simple types reject __init__/__new__ overrides, so snapshot
    # ownership identity here. from_buffer views bypass __call__ and keep
    # no baseline (their number is not owned yet), which is correct.
    def __call__(cls, *args: object, **kwargs: object) -> object:
        instance = super().__call__(*args, **kwargs)
        instance._creation_identity = snapshot_creation_identity(instance.value)
        return instance


class AcquiredDescriptor(ctypes.c_int, metaclass=_AcquiredDescriptorMeta):
    def fileno(self) -> int:
        return self.value

    def release(self) -> int:
        with DESCRIPTOR_CLOSE_LOCK:
            descriptor = self.value
            self.value = -1
            self._descriptor_close_state = None
            return descriptor

    def _close_state(self, descriptor: int) -> DescriptorCloseState:
        state = getattr(self, "_descriptor_close_state", None)
        if not isinstance(state, DescriptorCloseState) or state.descriptor != descriptor:
            state = DescriptorCloseState(descriptor)
            state.creation_identity = getattr(self, "_creation_identity", None)
            self._descriptor_close_state = state
        return state

    def _disarm_closed(self, descriptor: int) -> None:
        if self.value == descriptor:
            self.value = -1
            self._descriptor_close_state = None

    def _close_owned(self) -> None:
        with DESCRIPTOR_CLOSE_LOCK:
            descriptor = self.value
            if descriptor >= 0:
                close_descriptor_transition(
                    descriptor,
                    lambda: self._disarm_closed(descriptor),
                    self._close_state(descriptor),
                )

    def close(self) -> None:
        with DESCRIPTOR_CLOSE_LOCK:
            if self.value < 0:
                return
            descriptor = self.value
        try:
            run_owned_close(self._close_owned)
        except BaseException as primary_error:
            recover_control_interrupted_close(
                self._close_owned,
                primary_error,
                skip_retry_when_closed=lambda: descriptor_number_closed(descriptor),
            )
            raise
        leftover = self.release()
        if leftover >= 0:
            raise SimulatorLifecycleError("descriptor close ownership remained armed")

    def __del__(self) -> None:
        try:
            finalize_descriptor_close(
                self._close_owned,
                self.close,
                skip_retry_when_closed=lambda: descriptor_number_closed(self.fileno()),
            )
        except BaseException:
            pass


LIBSYSTEM.open.argtypes = (ctypes.c_char_p, ctypes.c_int)
LIBSYSTEM.open.restype = AcquiredDescriptor
LIBSYSTEM.openat.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int)
LIBSYSTEM.openat.restype = AcquiredDescriptor
LIBSYSTEM.fcntl.argtypes = (ctypes.c_int, ctypes.c_int)
LIBSYSTEM.fcntl.restype = AcquiredDescriptor
try:
    # pipe2 is absent from older macOS libsystem; import must survive so the
    # os.pipe fallback in acquire_pipe_descriptors can run there.
    LIBSYSTEM.pipe2.argtypes = (ctypes.POINTER(ctypes.c_int), ctypes.c_int)
    LIBSYSTEM.pipe2.restype = ctypes.c_int
except AttributeError:
    pass


def require_acquired_descriptor(
    descriptor: AcquiredDescriptor, path: str | bytes | Path | None = None
) -> AcquiredDescriptor:
    if descriptor.fileno() >= 0:
        return descriptor
    error = ctypes.get_errno()
    if path is None:
        raise OSError(error, os.strerror(error))
    raise OSError(error, os.strerror(error), path)


def acquire_open_descriptor(
    path: str | bytes | Path,
    flags: int,
    mode: int = 0,
    directory_descriptor: int | None = None,
) -> AcquiredDescriptor:
    encoded = os.fsencode(path)
    atomic_flags = flags | getattr(os, "O_CLOEXEC", 0)
    ctypes.set_errno(0)
    if directory_descriptor is None:
        result = LIBSYSTEM.open(encoded, atomic_flags, mode)
    else:
        result = LIBSYSTEM.openat(directory_descriptor, encoded, atomic_flags, mode)
    return require_acquired_descriptor(result, path)


def acquire_duplicate_descriptor(descriptor: int) -> AcquiredDescriptor:
    ctypes.set_errno(0)
    result = LIBSYSTEM.fcntl(descriptor, fcntl.F_DUPFD_CLOEXEC, 0)
    return require_acquired_descriptor(result)


def acquire_pipe_descriptors_fallback(storage: object) -> int:
    read_fd, write_fd = os.pipe()
    try:
        for descriptor in (read_fd, write_fd):
            flags = fcntl.fcntl(descriptor, fcntl.F_GETFD)
            fcntl.fcntl(descriptor, fcntl.F_SETFD, flags | fcntl.FD_CLOEXEC)
    except BaseException:
        for descriptor in (read_fd, write_fd):
            try:
                os.close(descriptor)
            except OSError:
                pass
        raise
    storage[0] = read_fd  # type: ignore[index]
    storage[1] = write_fd  # type: ignore[index]
    return 0


def _libsystem_pipe2_os_fallback(storage: object, flags: int) -> int:
    del flags
    return acquire_pipe_descriptors_fallback(storage)


if not hasattr(LIBSYSTEM, "pipe2"):
    # Host libsystem without pipe2 (older macOS runners): keep the LOAD_ATTR
    # site in acquire_pipe_descriptors working so worker-interrupt tracing
    # still reaches the opcode after the call; the fallback runs inside it.
    LIBSYSTEM.pipe2 = _libsystem_pipe2_os_fallback


def acquire_pipe_descriptors() -> tuple[AcquiredDescriptor, AcquiredDescriptor]:
    storage = (ctypes.c_int * 2)(-1, -1)
    read_descriptor = AcquiredDescriptor.from_buffer(storage, 0)
    write_descriptor = AcquiredDescriptor.from_buffer(
        storage, ctypes.sizeof(ctypes.c_int)
    )
    ctypes.set_errno(0)
    try:
        result = LIBSYSTEM.pipe2(storage, getattr(os, "O_CLOEXEC", 0))
    except AttributeError:
        # Host libsystem without pipe2 (older macOS runners): os.pipe plus
        # explicit CLOEXEC keeps the same owned-descriptor contract.
        try:
            result = acquire_pipe_descriptors_fallback(storage)
        except BaseException as fallback_error:
            complete_owned_cleanup(
                [
                    ("direct pipe read close failed", read_descriptor.close),
                    ("direct pipe write close failed", write_descriptor.close),
                ],
                fallback_error,
            )
            raise
    except BaseException as error:
        complete_owned_cleanup(
            [
                ("direct pipe read close failed", read_descriptor.close),
                ("direct pipe write close failed", write_descriptor.close),
            ],
            error,
        )
        raise
    if result != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))
    return read_descriptor, write_descriptor


def interruption_safe_call(
    operation: Callable[[], DeadlineResult],
) -> DeadlineResult:
    completed = threading.Event()
    outcome: list[tuple[bool, object]] = []

    def invoke() -> None:
        try:
            outcome.append((True, operation()))
        except BaseException as error:
            outcome.append((False, error))
        finally:
            completed.set()

    worker = threading.Thread(target=invoke, daemon=True)
    try:
        worker.start()
        completed.wait()
    except BaseException as primary_error:
        if worker.ident is not None:
            while not completed.is_set():
                try:
                    completed.wait()
                except BaseException as cleanup_error:
                    append_secondary_error(
                        primary_error, "ownership handoff wait failed", cleanup_error
                    )
        raise
    succeeded, value = outcome[0]
    if succeeded:
        return cast(DeadlineResult, value)
    raise cast(BaseException, value)


def run_owned_close(operation: Callable[[], None]) -> None:
    if descriptor_close_lock_owned_by_current_thread():
        operation()
    else:
        interruption_safe_call(operation)


def recover_control_interrupted_close(
    operation: Callable[[], None],
    primary_error: BaseException,
    inline: bool = False,
    skip_retry_when_closed: Callable[[], bool] | None = None,
) -> None:
    if isinstance(primary_error, Exception):
        return
    if not inline and descriptor_close_lock_owned_by_current_thread():
        inline = True
    if skip_retry_when_closed is not None:
        try:
            if skip_retry_when_closed():
                return
        except BaseException:
            pass
    try:
        if inline:
            operation()
        else:
            interruption_safe_call(operation)
    except BaseException as cleanup_error:
        append_secondary_error(
            primary_error, "descriptor close recovery failed", cleanup_error
        )


def descriptor_close_lock_owned_by_current_thread() -> bool:
    ownership_check = getattr(DESCRIPTOR_CLOSE_LOCK, "_is_owned", None)
    return True if ownership_check is None else bool(ownership_check())


def finalize_descriptor_close(
    operation: Callable[[], None],
    close: Callable[[], None],
    skip_retry_when_closed: Callable[[], bool] | None = None,
) -> None:
    if not descriptor_close_lock_owned_by_current_thread():
        close()
        return
    try:
        operation()
    except BaseException as primary_error:
        recover_control_interrupted_close(
            operation,
            primary_error,
            inline=True,
            skip_retry_when_closed=skip_retry_when_closed,
        )
        raise


@dataclass(frozen=True)
class AttemptOutcome:
    returncode: int
    output: str
    timeout_reason: str | None
    process_evidence: str
    cleanup_error: str | None = None


@dataclass(frozen=True)
class LaunchdJob:
    label: str
    service: str
    root: Path
    stdout_path: Path
    stderr_path: Path
    status_path: Path
    identity_path: Path
    coalition_path: Path
    acknowledgement_path: Path
    coalition_id: int | None = None


@dataclass(frozen=True)
class ContainmentCleanupDeadlines:
    signal_by: float
    drain_by: float
    bootout_by: float
    bootout_cleanup_by: float
    confirmation_by: float


@dataclass(frozen=True)
class ProcessIdentity:
    pid: int
    started_at: tuple[int, int]
    audit_token: tuple[int, ...] | None = None


@dataclass(eq=False)
class DirectDescriptorOwner:
    descriptor: int | AcquiredDescriptor
    source_descriptors: set[int] | None = None
    _armed: bool = field(default=True, init=False, repr=False)
    _pending_descriptor: int = field(default=-1, init=False, repr=False)
    _pending_close_state: DescriptorCloseState | None = field(
        default=None, init=False, repr=False
    )

    def __post_init__(self) -> None:
        try:
            number = self.fileno()
        except BaseException:
            number = -1
        self._creation_identity = snapshot_creation_identity(number)

    def fileno(self) -> int:
        if isinstance(self.descriptor, AcquiredDescriptor):
            return self.descriptor.fileno()
        return self.descriptor

    def __index__(self) -> int:
        return self.fileno()

    def __int__(self) -> int:
        return self.fileno()

    def __str__(self) -> str:
        return str(self.fileno())

    def _close_pending(self) -> None:
        with DESCRIPTOR_CLOSE_LOCK:
            descriptor = self._pending_descriptor
            if descriptor >= 0:
                if self._pending_close_state is None:
                    self._pending_close_state = DescriptorCloseState(descriptor)
                    self._pending_close_state.creation_identity = getattr(
                        self, "_creation_identity", None
                    )
                close_descriptor_transition(
                    descriptor,
                    lambda: self._disarm_closed(descriptor),
                    self._pending_close_state,
                )
        self._pending_descriptor = -1
        self._pending_close_state = None
        self._armed = False

    def _disarm_closed(self, descriptor: int) -> None:
        if self._pending_descriptor == descriptor:
            self._pending_descriptor = -1
            self._pending_close_state = None
            self._armed = False

    def disarm_alias(self, descriptor: int) -> None:
        with DESCRIPTOR_CLOSE_LOCK:
            if self._armed and self.fileno() == descriptor:
                if isinstance(self.descriptor, AcquiredDescriptor):
                    self.descriptor = self.descriptor.release()
                self._armed = False

    def _close_owned(self) -> None:
        with DESCRIPTOR_CLOSE_LOCK:
            if not self._armed:
                return
            if self._pending_descriptor < 0:
                descriptor = self.fileno()
                if descriptor < 0:
                    self._armed = False
                    return
                if (
                    self.source_descriptors is not None
                    and descriptor in self.source_descriptors
                ):
                    return
                self._pending_descriptor = descriptor
            if isinstance(self.descriptor, AcquiredDescriptor):
                self.descriptor.release()
            self.descriptor = -1
        self._close_pending()

    def close(self) -> None:
        descriptor = self.fileno()
        try:
            run_owned_close(self._close_owned)
        except BaseException as primary_error:
            recover_control_interrupted_close(
                self._close_owned,
                primary_error,
                skip_retry_when_closed=lambda: descriptor_number_closed(descriptor),
            )
            raise

    def __eq__(self, other: object) -> bool:
        if isinstance(other, DirectDescriptorOwner):
            return self.fileno() == other.fileno()
        return self.fileno() == other

    def __del__(self) -> None:
        try:
            finalize_descriptor_close(
                self._close_owned,
                self.close,
                skip_retry_when_closed=lambda: descriptor_number_closed(self.fileno()),
            )
        except BaseException:
            pass


DirectPeer = int | DirectDescriptorOwner | socket.socket
OwnedDescriptor = int | DirectDescriptorOwner


def descriptor_number(descriptor: OwnedDescriptor) -> int:
    return descriptor if isinstance(descriptor, int) else descriptor.fileno()


@dataclass(frozen=True)
class DarwinDirectAncestry:
    identity: ProcessIdentity
    unique_id: int
    parent_unique_id: int
    original_parent_version: int


@dataclass
class DirectChannel:
    descriptor: int
    key: bytes
    target_exec_required: bool = False
    buffer: bytes = b""
    sequence: int = 0
    wrapper: ProcessIdentity | None = None
    target: ProcessIdentity | None = None
    target_exec_observed: bool = False
    target_identities: set[ProcessIdentity] = field(default_factory=set)
    descendants: set[ProcessIdentity] = field(default_factory=set)
    returncode: int | None = None
    failure: str | None = None
    closed: bool = False
    descriptor_owner: DirectDescriptorOwner | None = None
    wrapper_listener: int = -1
    wrapper_listener_owner: DirectDescriptorOwner | None = None
    wrapper_pending_peer: DirectPeer = -1
    wrapper_peer: DirectPeer = -1
    target_listener: int = -1
    target_listener_owner: DirectDescriptorOwner | None = None
    target_pending_peer: DirectPeer = -1
    target_peer: DirectPeer = -1
    wrapper_socket_path: Path | None = None
    target_socket_path: Path | None = None
    peer_identity_required: bool = False
    wrapper_ready: bool = False

    def __post_init__(self) -> None:
        if self.descriptor_owner is None and self.descriptor >= 0:
            self.descriptor_owner = DirectDescriptorOwner(self.descriptor)
        if self.wrapper_listener_owner is None and self.wrapper_listener >= 0:
            self.wrapper_listener_owner = DirectDescriptorOwner(
                self.wrapper_listener
            )
        if self.target_listener_owner is None and self.target_listener >= 0:
            self.target_listener_owner = DirectDescriptorOwner(self.target_listener)


@dataclass
class DirectReporter:
    descriptor: int
    key: bytes
    sequence: int = 0
    status_sent: bool = False
    failure_sent: bool = False


@dataclass(frozen=True)
class DirectParentLink:
    """The wrapper's tie to the runner that spawned it.

    Only that runner can read status, census descendants, and reap the
    target. Once it exits (the wrapper is reparented) or closes the control
    socket, the wrapper is released and must stop instead of polling forever.
    """

    pid: int
    control_peer: DirectPeer


@dataclass(frozen=True)
class DirectJob:
    root: Path
    stdout_path: Path
    stderr_path: Path
    process: subprocess.Popen[bytes]
    identity: ProcessIdentity
    channel: DirectChannel
    wrapper_reap_seconds: float = DIRECT_WRAPPER_REAP_SECONDS
    marker: str | None = None


@dataclass(frozen=True)
class DirectCompletion:
    returncode: int | None
    stdout: str
    stderr: str
    cleanup_error: str | None


@dataclass
class DirectSpawnResources:
    root: Path | None = None
    descriptors: set[int] = field(default_factory=set)
    process: subprocess.Popen[bytes] | None = None


@dataclass(frozen=True)
class DirectPeerEndpoints:
    wrapper_path: Path
    parent_target_path: Path
    wrapper_target_path: Path
    wrapper_listener: int
    target_listener: int


@dataclass(frozen=True)
class PendingDirectJob:
    root: Path
    stdout_path: Path
    stderr_path: Path
    process: subprocess.Popen[bytes]
    channel: DirectChannel
    acknowledgement_write: int


@dataclass(frozen=True)
class LifecycleOutcome:
    args: list[str]
    returncode: int
    stdout: str
    stderr: str


@dataclass(frozen=True)
class SimulatorDestination:
    raw: str
    name: str | None
    udid: str | None
    os_version: str | None
    architecture: str | None


@dataclass(frozen=True)
class SimulatorCandidate:
    name: str
    udid: str
    state: str
    runtime: tuple[int, ...]


def tests_completed(output: str, completion_marker: str) -> bool:
    return completion_marker in output and any(
        pattern.search(output) for pattern in FINAL_TEST_MARKERS
    )


def bounded_wait(deadline: float | None, maximum: float) -> float:
    if deadline is None:
        return maximum
    return max(0.0, min(maximum, deadline - time.monotonic()))


def reserved_deadline(deadline: float | None, reserve: float) -> float | None:
    return None if deadline is None else deadline - reserve


def direct_handshake_progress_deadline(
    setup_deadline: float | None,
) -> float:
    progress_by = time.monotonic() + DIRECT_WRAPPER_HANDSHAKE_SECONDS
    if setup_deadline is None:
        return progress_by
    return min(progress_by, setup_deadline)


def peer_identity_poll_deadline(deadline: float) -> float:
    remaining = max(0.0, deadline - time.monotonic())
    reserve = min(PEER_IDENTITY_COMPLETION_RESERVE_SECONDS, remaining / 2.0)
    return deadline - max(DESCENDANT_POLL_SECONDS, reserve)


def deadline_call(
    operation: Callable[[], DeadlineResult],
    deadline: float | None,
    timeout_message: str,
) -> DeadlineResult:
    if deadline is None:
        return operation()
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise OperationDeadlineExpired(timeout_message)
    completed = threading.Event()
    outcome: list[tuple[bool, object]] = []

    def invoke() -> None:
        try:
            outcome.append((True, operation()))
        except BaseException as error:
            outcome.append((False, error))
        finally:
            completed.set()

    threading.Thread(target=invoke, daemon=True).start()
    if not completed.wait(remaining):
        raise OperationDeadlineExpired(timeout_message)
    succeeded, value = outcome[0]
    if succeeded:
        return cast(DeadlineResult, value)
    raise cast(BaseException, value)


def signal_pid(pid: int, requested: signal.Signals) -> bool:
    try:
        os.kill(pid, requested)
        return True
    except (PermissionError, ProcessLookupError):
        return False


def unique_identifier_info(pid: int) -> ProcUniqueIdentifierInfo | None:
    assert LIBPROC is not None
    info = ProcUniqueIdentifierInfo()
    size = LIBPROC.proc_pidinfo(
        pid,
        PROC_PIDUNIQIDENTIFIERINFO,
        0,
        ctypes.byref(info),
        ctypes.sizeof(info),
    )
    return info if size == ctypes.sizeof(info) else None


def unique_process_identity(pid: int, info: ProcUniqueIdentifierInfo) -> ProcessIdentity:
    values = [0] * 8
    values[5] = pid
    values[7] = info.p_idversion
    return ProcessIdentity(pid, (info.p_uniqueid, info.p_idversion), tuple(values))


def darwin_process_start_abstime(pid: int) -> int | None:
    assert LIBPROC is not None
    info = RusageInfoV0()
    result = LIBPROC.proc_pid_rusage(pid, RUSAGE_INFO_V0, ctypes.byref(info))
    if result != 0 or not info.ri_proc_start_abstime:
        return None
    return int(info.ri_proc_start_abstime)


def darwin_process_cpu_seconds(pid: int) -> float | None:
    if LIBPROC is None:
        return None
    info = RusageInfoV0()
    if LIBPROC.proc_pid_rusage(pid, RUSAGE_INFO_V0, ctypes.byref(info)) != 0:
        return None
    # rusage times are Mach absolute-time ticks, not nanoseconds, on Apple
    # silicon.
    timebase = MachTimebaseInfo()
    if LIBSYSTEM.mach_timebase_info(ctypes.byref(timebase)) != 0 or not timebase.denom:
        return None
    ticks = info.ri_user_time + info.ri_system_time
    return ticks * timebase.numer / timebase.denom / 1e9


def darwin_task_audit_token(task: int, pid: int) -> tuple[int, ...] | None:
    token = AuditToken()
    count = ctypes.c_uint32(TASK_AUDIT_TOKEN_COUNT)
    values = ctypes.cast(ctypes.byref(token), ctypes.POINTER(ctypes.c_int))
    result = LIBSYSTEM.task_info(task, TASK_AUDIT_TOKEN, values, ctypes.byref(count))
    token_values = tuple(token.values)
    if (
        result != 0
        or count.value != TASK_AUDIT_TOKEN_COUNT
        or token_values[5] != pid
        or token_values[7] <= 0
    ):
        return None
    return token_values


def darwin_peer_audit_token(descriptor: int, pid: int) -> tuple[int, ...] | None:
    try:
        peer = duplicate_direct_socket(descriptor)
    except BaseException:
        return None
    content = None
    try:
        content = peer.getsockopt(SOL_LOCAL, LOCAL_PEERTOKEN, ctypes.sizeof(AuditToken))
    except BaseException:
        content = None
    try:
        peer.close()
    except BaseException:
        return None
    if content is None or len(content) != ctypes.sizeof(AuditToken):
        return None
    token_values = tuple(AuditToken.from_buffer_copy(content).values)
    if token_values[5] != pid or token_values[7] <= 0:
        return None
    return token_values


def darwin_socketpair_audit_token(pid: int) -> tuple[int, ...] | None:
    try:
        local, peer = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    except OSError:
        return None
    token = None
    closed = True
    try:
        token = darwin_peer_audit_token(local.fileno(), pid)
    except BaseException:
        token = None
    finally:
        for endpoint in (local, peer):
            try:
                endpoint.close()
            except BaseException:
                closed = False
    return token if closed else None


def darwin_self_audit_token(pid: int) -> tuple[int, ...] | None:
    token = darwin_task_audit_token(LIBSYSTEM.mach_task_self(), pid)
    return token if token is not None else darwin_socketpair_audit_token(pid)


def darwin_process_audit_token(pid: int) -> tuple[int, ...] | None:
    if pid == os.getpid():
        return darwin_self_audit_token(pid)
    self_task = LIBSYSTEM.mach_task_self()
    task = ctypes.c_uint32()
    if LIBSYSTEM.task_name_for_pid(self_task, pid, ctypes.byref(task)) != 0:
        return None
    if not task.value:
        return None
    try:
        token = darwin_task_audit_token(task.value, pid)
    finally:
        released = LIBSYSTEM.mach_port_deallocate(self_task, task.value) == 0
    return token if released else None


def stable_darwin_process_identity(pid: int) -> ProcessIdentity | None:
    first_token = darwin_process_audit_token(pid)
    first_start = darwin_process_start_abstime(pid)
    second_start = darwin_process_start_abstime(pid)
    second_token = darwin_process_audit_token(pid)
    if (
        first_token is None
        or first_start is None
        or second_token is None
        or first_start != second_start
        or first_token != second_token
    ):
        return None
    return ProcessIdentity(pid, (first_start, 0), first_token)


def darwin_peer_identity_sample(
    descriptor: int, pid: int
) -> tuple[int, tuple[int, ...]] | None:
    first_start = darwin_process_start_abstime(pid)
    token = darwin_peer_audit_token(descriptor, pid)
    second_start = darwin_process_start_abstime(pid)
    if token is None or first_start is None or first_start != second_start:
        return None
    return first_start, token


def stable_darwin_peer_identity(
    descriptor: int, pid: int
) -> ProcessIdentity | None:
    if descriptor < 0:
        raise SimulatorLifecycleError("direct peer descriptor unavailable")
    previous = darwin_peer_identity_sample(descriptor, pid)
    if previous is None:
        return None
    for _ in range(DARWIN_PEER_IDENTITY_SAMPLES - 1):
        current = darwin_peer_identity_sample(descriptor, pid)
        if current is None or current[0] != previous[0]:
            return None
        if current[1] == previous[1]:
            return ProcessIdentity(pid, (current[0], 0), current[1])
        previous = current
    return None


def stable_darwin_direct_ancestry(pid: int) -> DarwinDirectAncestry | None:
    first_info = unique_identifier_info(pid)
    first = stable_darwin_process_identity(pid) if first_info is not None else None
    second = stable_darwin_process_identity(pid) if first is not None else None
    second_info = unique_identifier_info(pid) if second is not None else None
    if (
        first_info is None
        or first is None
        or first != second
        or second_info is None
        or first_info.p_uniqueid != second_info.p_uniqueid
        or first_info.p_puniqueid != second_info.p_puniqueid
        or first_info.p_idversion != second_info.p_idversion
        or first_info.p_orig_ppidversion != second_info.p_orig_ppidversion
        or direct_audit_pid_version(first) != first_info.p_idversion
        or first_info.p_uniqueid <= 0
    ):
        return None
    return DarwinDirectAncestry(
        first,
        first_info.p_uniqueid,
        first_info.p_puniqueid,
        first_info.p_orig_ppidversion,
    )


def stable_darwin_process_info(
    pid: int,
) -> tuple[ProcessIdentity, ProcBSDInfo] | None:
    first = unique_identifier_info(pid)
    info = ProcBSDInfo()
    size = LIBPROC.proc_pidinfo(
        pid, PROC_PIDTBSDINFO, 0, ctypes.byref(info), ctypes.sizeof(info)
    )
    second = unique_identifier_info(pid)
    if (
        first is None
        or second is None
        or first.p_uniqueid != second.p_uniqueid
        or first.p_idversion != second.p_idversion
        or size != ctypes.sizeof(info)
        or info.pbi_pid != pid
    ):
        return None
    identity = unique_process_identity(pid, first)
    return identity, info


def darwin_process_record(pid: int) -> tuple[ProcessIdentity, int] | None:
    record = stable_darwin_process_info(pid)
    if record is None:
        return None
    identity, info = record
    return identity, info.pbi_ppid


def darwin_process_path(pid: int) -> str:
    assert LIBPROC is not None
    buffer = ctypes.create_string_buffer(PROCESS_PATH_BUFFER_BYTES)
    size = LIBPROC.proc_pidpath(pid, buffer, len(buffer))
    if size <= 0:
        return ""
    return buffer.value.decode("utf-8", errors="replace")


def darwin_process_owner(pid: int) -> str:
    # The short BSD record skips the same-user check, so it can still name
    # the owner of a process that refused a signal for credential reasons.
    assert LIBPROC is not None
    info = ProcShortBSDInfo()
    size = LIBPROC.proc_pidinfo(
        pid, PROC_PIDT_SHORTBSDINFO, 0, ctypes.byref(info), ctypes.sizeof(info)
    )
    if size != ctypes.sizeof(info):
        return "owner unavailable"
    return f"uid {info.pbsi_uid} ruid {info.pbsi_ruid} svuid {info.pbsi_svuid}"


def darwin_process_detail(pid: int) -> str:
    path = darwin_process_path(pid) or "path unavailable"
    return f"pid {pid} {path!r} {darwin_process_owner(pid)}"


def darwin_process_arguments(pid: int) -> bytes | None:
    mib = (ctypes.c_int * 3)(CTL_KERN, KERN_PROCARGS2, pid)
    size = ctypes.c_size_t()
    if LIBSYSTEM.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0:
        return None
    if size.value <= ctypes.sizeof(ctypes.c_int) or size.value > PROCESS_ARGUMENTS_LIMIT_BYTES:
        return None
    buffer = ctypes.create_string_buffer(size.value)
    if LIBSYSTEM.sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) != 0:
        return None
    return bytes(buffer.raw[: size.value])


def darwin_environment_entries(arguments: bytes) -> set[bytes] | None:
    integer_size = ctypes.sizeof(ctypes.c_int)
    if len(arguments) <= integer_size:
        return None
    argument_count = int.from_bytes(arguments[:integer_size], sys.byteorder, signed=True)
    if argument_count < 0:
        return None
    cursor = arguments.find(b"\0", integer_size)
    if cursor < 0:
        return None
    cursor += 1
    while cursor < len(arguments) and arguments[cursor] == 0:
        cursor += 1
    for _ in range(argument_count):
        cursor = arguments.find(b"\0", cursor)
        if cursor < 0:
            return None
        cursor += 1
    entries: set[bytes] = set()
    while cursor < len(arguments):
        end = arguments.find(b"\0", cursor)
        if end < 0:
            return None
        if end == cursor:
            return entries
        entries.add(arguments[cursor:end])
        cursor = end + 1
    return entries


def marked_darwin_process_identity(
    pid: int, marker_entry: bytes
) -> ProcessIdentity | None:
    first = direct_process_identity(pid)
    arguments = darwin_process_arguments(pid) if first is not None else None
    entries = darwin_environment_entries(arguments) if arguments is not None else None
    if entries is None or marker_entry not in entries:
        return None
    second = direct_process_identity(pid)
    return second if second is not None and same_direct_process(first, second) else None


def collect_marked_darwin_processes(
    marker: str,
    deadline: float,
    identities: set[ProcessIdentity] | None = None,
) -> set[ProcessIdentity]:
    timeout_message = "direct Darwin marker census deadline expired"
    marker_entry = f"{DIRECT_JOB_ENVIRONMENT}={marker}".encode()
    observed = identities if identities is not None else set()
    for pid in all_process_ids(deadline, timeout_message):
        require_census_budget(deadline, timeout_message)
        identity = marked_darwin_process_identity(pid, marker_entry)
        if identity is not None:
            observed.add(identity)
        require_census_budget(deadline, timeout_message)
    return observed


def inspect_marked_darwin_processes(
    marker: str,
    deadline: float,
    identities: set[ProcessIdentity] | None = None,
) -> set[ProcessIdentity]:
    observed = identities if identities is not None else set()
    return deadline_call(
        lambda: collect_marked_darwin_processes(marker, deadline, observed),
        deadline,
        "direct Darwin marker census deadline expired",
    )


def darwin_process_snapshot(pid: int) -> dict[str, object] | None:
    record = stable_darwin_process_info(pid)
    if record is None:
        return None
    identity, info = record
    path = darwin_process_path(pid)
    current = unique_identifier_info(pid)
    if current is None or (
        current.p_uniqueid,
        current.p_idversion,
    ) != identity.started_at:
        return None
    raw_name = bytes(info.pbi_name).split(b"\0", 1)[0]
    return {
        "identity": list(identity.started_at),
        "name": raw_name.decode("utf-8", errors="replace"),
        "path": path,
        "pid": pid,
        "ppid": info.pbi_ppid,
        "started_at": [info.pbi_start_tvsec, info.pbi_start_tvusec],
        "status": info.pbi_status,
    }


def host_process_census(deadline: float) -> str:
    lines = ["source=Darwin libproc stable process census"]
    for pid in all_process_ids(deadline):
        require_census_budget(deadline)
        snapshot = darwin_process_snapshot(pid)
        if snapshot is not None:
            lines.append(json.dumps(snapshot, sort_keys=True))
    return "\n".join(lines) + "\n"


def process_record(pid: int) -> tuple[ProcessIdentity, int] | None:
    if LIBPROC is not None:
        return darwin_process_record(pid)
    try:
        fields = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8").rsplit(") ", 1)[1].split()
    except (FileNotFoundError, IndexError, OSError):
        return None
    return ProcessIdentity(pid, (int(fields[19]), 0)), int(fields[1])


def process_identity(pid: int) -> ProcessIdentity | None:
    record = process_record(pid)
    return None if record is None else record[0]


def direct_identity(identity: ProcessIdentity) -> ProcessIdentity:
    if LIBPROC is None:
        return identity
    return replace(identity, started_at=(identity.started_at[0], 0))


def direct_process_record(pid: int) -> tuple[ProcessIdentity, int] | None:
    record = process_record(pid)
    if record is None:
        return None
    identity, parent_pid = record
    return direct_identity(identity), parent_pid


def direct_process_identity(pid: int) -> ProcessIdentity | None:
    if LIBPROC is not None:
        return stable_darwin_process_identity(pid)
    record = direct_process_record(pid)
    return None if record is None else record[0]


def direct_identity_key(identity: ProcessIdentity) -> tuple[int, tuple[int, int]]:
    return identity.pid, identity.started_at


def same_direct_process(first: ProcessIdentity, second: ProcessIdentity) -> bool:
    return direct_identity_key(first) == direct_identity_key(second)


def direct_audit_pid_version(identity: ProcessIdentity) -> int | None:
    token = identity.audit_token
    if token is None or token[5] != identity.pid or token[7] <= 0:
        return None
    return token[7]


def direct_wrapper_process_identity(pid: int) -> ProcessIdentity | None:
    if LIBPROC is None:
        return direct_process_identity(pid)
    first_start = darwin_process_start_abstime(pid)
    first_info = unique_identifier_info(pid)
    second_info = unique_identifier_info(pid)
    second_start = darwin_process_start_abstime(pid)
    if (
        first_start is None
        or first_start != second_start
        or first_info is None
        or second_info is None
        or first_info.p_uniqueid <= 0
        or first_info.p_uniqueid != second_info.p_uniqueid
        or first_info.p_idversion <= 0
        or first_info.p_idversion != second_info.p_idversion
    ):
        return None
    identity = ProcessIdentity(
        pid, (first_start, 0), unique_process_identity(pid, first_info).audit_token
    )
    return identity if direct_audit_pid_version(identity) is not None else None


def peer_identity_covers_exec_report(
    reported: ProcessIdentity, current: ProcessIdentity
) -> bool:
    reported_version = direct_audit_pid_version(reported)
    current_version = direct_audit_pid_version(current)
    return (
        same_direct_process(reported, current)
        and reported.audit_token is not None
        and current.audit_token is not None
        and reported_version is not None
        and current_version is not None
        and current_version >= reported_version
    )


def peer_identity_precedes_exec_report(
    reported: ProcessIdentity, current: ProcessIdentity
) -> bool:
    reported_version = direct_audit_pid_version(reported)
    current_version = direct_audit_pid_version(current)
    return (
        same_direct_process(reported, current)
        and reported.audit_token is not None
        and current.audit_token is not None
        and reported_version is not None
        and current_version is not None
        and current_version < reported_version
    )


def validate_direct_target_transition(
    previous: ProcessIdentity, current: ProcessIdentity
) -> None:
    previous_version = direct_audit_pid_version(previous)
    current_version = direct_audit_pid_version(current)
    if (
        not same_direct_process(previous, current)
        or previous_version is None
        or current_version is None
        or current_version <= previous_version
    ):
        raise SimulatorLifecycleError("invalid direct target exec identity")


def resource_coalition_id(pid: int) -> int | None:
    if LIBPROC is None:
        raise SimulatorLifecycleError("Darwin coalition inspection is unavailable")
    info = ProcCoalitionInfo()
    size = LIBPROC.proc_pidinfo(
        pid,
        PROC_PIDCOALITIONINFO,
        0,
        ctypes.byref(info),
        ctypes.sizeof(info),
    )
    if size == 0:
        return None
    if size != ctypes.sizeof(info):
        raise SimulatorLifecycleError("invalid Darwin coalition record")
    return int(info.coalition_id[COALITION_TYPE_RESOURCE])


def require_census_budget(
    deadline: float,
    timeout_message: str = "Darwin coalition census deadline expired",
) -> None:
    if time.monotonic() >= deadline:
        raise SimulatorLifecycleError(timeout_message)


def all_process_ids(
    deadline: float,
    timeout_message: str = "Darwin coalition census deadline expired",
) -> list[int]:
    if LIBPROC is None:
        raise SimulatorLifecycleError("Darwin process census is unavailable")
    require_census_budget(deadline, timeout_message)
    capacity = LIBPROC.proc_listallpids(None, 0)
    require_census_budget(deadline, timeout_message)
    if capacity <= 0:
        raise SimulatorLifecycleError("Darwin process census failed")
    while time.monotonic() < deadline:
        values = (ctypes.c_int * capacity)()
        count = LIBPROC.proc_listallpids(values, ctypes.sizeof(values))
        require_census_budget(deadline, timeout_message)
        if count < 0:
            raise SimulatorLifecycleError("Darwin process census failed")
        if count < capacity:
            return [pid for pid in values[:count] if pid > 0]
        observed = LIBPROC.proc_listallpids(None, 0)
        if observed <= 0:
            raise SimulatorLifecycleError("Darwin process census failed")
        capacity = max(capacity * 2, observed + 1)
    raise SimulatorLifecycleError("Darwin process census deadline expired")


def inspect_coalition_member(pid: int, coalition_id: int) -> ProcessIdentity | None:
    first = resource_coalition_id(pid)
    if first != coalition_id:
        return None
    first_info = unique_identifier_info(pid)
    second = resource_coalition_id(pid)
    second_info = unique_identifier_info(pid)
    third = resource_coalition_id(pid)
    if first_info is None and third is None:
        return None
    if second != coalition_id or third != coalition_id:
        return None
    if first_info is None or second_info is None:
        raise SimulatorLifecycleError("coalition member identity unavailable")
    if (
        first_info.p_uniqueid != second_info.p_uniqueid
        or first_info.p_idversion != second_info.p_idversion
    ):
        return None
    return unique_process_identity(pid, first_info)


def coalition_member_identity(
    pid: int, coalition_id: int, deadline: float | None = None
) -> ProcessIdentity | None:
    return deadline_call(
        lambda: inspect_coalition_member(pid, coalition_id),
        deadline,
        "Darwin coalition member lookup deadline expired",
    )


def inspect_coalition_members(
    coalition_id: int, deadline: float
) -> list[ProcessIdentity]:
    members = []
    for pid in all_process_ids(deadline):
        require_census_budget(deadline)
        identity = inspect_coalition_member(pid, coalition_id)
        if identity is not None:
            members.append(identity)
    return members


def coalition_members(coalition_id: int, deadline: float) -> list[ProcessIdentity]:
    require_census_budget(deadline)
    return deadline_call(
        lambda: inspect_coalition_members(coalition_id, deadline),
        deadline,
        "Darwin coalition census deadline expired",
    )


def identity_is_live(identity: ProcessIdentity) -> bool:
    return process_identity(identity.pid) == identity


def audit_token_signal_error(
    token_values: tuple[int, ...], requested: signal.Signals
) -> int:
    # libproc returns the kernel errno itself (EPERM for a credential or MAC
    # denial, ESRCH for a stale token) and 0 after delivery.
    assert LIBPROC is not None
    token = AuditToken()
    token.values[:] = token_values
    return int(
        LIBPROC.proc_signal_with_audittoken(ctypes.byref(token), int(requested))
    )


def signal_audit_token(
    token_values: tuple[int, ...], requested: signal.Signals
) -> bool:
    return audit_token_signal_error(token_values, requested) == 0


def signal_identity(identity: ProcessIdentity, requested: signal.Signals) -> bool:
    if LIBPROC is not None:
        return identity.audit_token is not None and signal_audit_token(
            identity.audit_token, requested
        )
    return identity_is_live(identity) and signal_pid(identity.pid, requested)


def atomic_temporary_path(path: Path) -> Path:
    return path.with_suffix(f".{secrets.token_hex(8)}.tmp")


@dataclass
class AtomicWrite:
    destination: Path
    temporary: Path
    descriptor: OwnedDescriptor
    directory_descriptor: OwnedDescriptor
    directory_identity: tuple[int, int]
    destination_name: str
    temporary_name: str
    destination_identity: tuple[int, int] | None
    temporary_identity: tuple[int, int]
    cleanup_identity: tuple[int, int] | None


def atomic_file_identity(status: os.stat_result) -> tuple[int, int]:
    return status.st_dev, status.st_ino


def canonical_atomic_path(path: Path) -> Path:
    if ".." in path.parts:
        raise OSError("invalid atomic path")
    absolute = Path(os.path.abspath(path))
    parts = absolute.parts
    if len(parts) > 1 and parts[1] in {"tmp", "var"}:
        return Path("/private", *parts[1:])
    return absolute


def validated_atomic_paths(path: Path, temporary: Path) -> tuple[Path, Path]:
    destination = canonical_atomic_path(path)
    candidate = canonical_atomic_path(temporary)
    prefix = f"{destination.with_suffix('').name}."
    if candidate.parent != destination.parent:
        raise OSError("invalid atomic temporary path")
    if not candidate.name.startswith(prefix) or not candidate.name.endswith(".tmp"):
        raise OSError("invalid atomic temporary path")
    token = candidate.name[len(prefix) : -len(".tmp")]
    expected = destination.with_suffix(f".{token}.tmp")
    if not re.fullmatch(r"[0-9a-f]{16}", token) or candidate != expected:
        raise OSError("invalid atomic temporary path")
    return destination, candidate


def close_atomic_descriptors(
    descriptors: Iterable[OwnedDescriptor], primary_error: BaseException | None
) -> None:
    first_error = primary_error
    for descriptor in descriptors:
        try:
            if isinstance(descriptor, DirectDescriptorOwner):
                descriptor.close()
            else:
                os.close(descriptor)
        except BaseException as error:
            if first_error is None:
                first_error = error
            else:
                append_secondary_error(first_error, "atomic descriptor close failed", error)
    if primary_error is None and first_error is not None:
        raise first_error


def append_atomic_descriptor(
    descriptors: list[OwnedDescriptor], descriptor: int | AcquiredDescriptor
) -> DirectDescriptorOwner:
    owner = DirectDescriptorOwner(descriptor)
    descriptors.append(owner)
    return owner


def prepend_atomic_descriptor(
    descriptors: list[OwnedDescriptor], descriptor: int | AcquiredDescriptor
) -> DirectDescriptorOwner:
    owner = DirectDescriptorOwner(descriptor)
    descriptors.insert(0, owner)
    return owner


def open_atomic_directory(path: Path) -> OwnedDescriptor:
    flags = os.O_RDONLY | os.O_DIRECTORY | getattr(os, "O_NOFOLLOW", 0)
    descriptors: list[OwnedDescriptor] = []
    try:
        root = interruption_safe_call(
            lambda: append_atomic_descriptor(
                descriptors, acquire_open_descriptor("/", flags)
            )
        )
        for component in path.parts[1:]:
            interruption_safe_call(
                lambda component=component: append_atomic_descriptor(
                    descriptors,
                    acquire_open_descriptor(
                        component,
                        flags,
                        directory_descriptor=descriptor_number(descriptors[-1]),
                    ),
                )
            )
    except BaseException as error:
        close_atomic_descriptors(reversed(descriptors), error)
        raise
    directory_descriptor = descriptors.pop()
    try:
        close_atomic_descriptors(reversed(descriptors), None)
    except BaseException as error:
        close_atomic_descriptors((directory_descriptor,), error)
        raise
    return directory_descriptor


def validate_atomic_directory(write: AtomicWrite) -> None:
    descriptor = open_atomic_directory(write.destination.parent)
    primary_error: BaseException | None = None
    try:
        identity = atomic_file_identity(os.fstat(descriptor))
        if identity != write.directory_identity:
            raise OSError("atomic destination directory changed")
    except BaseException as error:
        primary_error = error
        raise
    finally:
        close_atomic_descriptors((descriptor,), primary_error)


def sync_atomic_directory(
    write: AtomicWrite,
    deadline: float | None = None,
    label: str = "atomic directory synchronization",
) -> None:
    if deadline is None:
        os.fsync(descriptor_number(write.directory_descriptor))
        return
    sync_atomic_directory_bounded(write, deadline, label)


def acknowledge_atomic_namespace(
    write: AtomicWrite,
    primary_error: BaseException,
    label: str,
    deadline: float | None = None,
) -> None:
    try:
        sync_atomic_directory(write, deadline, label)
    except BaseException as sync_error:
        append_secondary_error(primary_error, f"{label} durability failed", sync_error)


def atomic_entry_identity(
    write: AtomicWrite, name: str, label: str, missing: bool = False
) -> tuple[int, int] | None:
    try:
        status = os.stat(
            name,
            dir_fd=descriptor_number(write.directory_descriptor),
            follow_symlinks=False,
        )
    except FileNotFoundError:
        if missing:
            return None
        raise OSError(f"{label} unavailable") from None
    if not stat.S_ISREG(status.st_mode):
        raise OSError(f"{label} is not a regular file")
    if status.st_uid != os.geteuid() or status.st_nlink != 1:
        raise OSError(f"untrusted {label} file")
    return atomic_file_identity(status)


def atomic_destination_identity(write: AtomicWrite) -> tuple[int, int] | None:
    return atomic_entry_identity(
        write, write.destination_name, "atomic destination", missing=True
    )


def atomic_entry_exists(write: AtomicWrite, name: str) -> bool:
    try:
        os.stat(
            name,
            dir_fd=descriptor_number(write.directory_descriptor),
            follow_symlinks=False,
        )
    except FileNotFoundError:
        return False
    return True


def atomic_raw_identity(write: AtomicWrite, name: str) -> tuple[int, int] | None:
    try:
        status = os.stat(
            name,
            dir_fd=descriptor_number(write.directory_descriptor),
            follow_symlinks=False,
        )
    except FileNotFoundError:
        return None
    return atomic_file_identity(status)


def validate_atomic_temporary_file(write: AtomicWrite) -> None:
    try:
        descriptor_status = os.fstat(descriptor_number(write.descriptor))
        path_identity = atomic_entry_identity(
            write, write.temporary_name, "atomic temporary file"
        )
    except OSError as error:
        raise OSError("untrusted atomic temporary file") from error
    trusted = (
        stat.S_ISREG(descriptor_status.st_mode)
        and descriptor_status.st_uid == os.geteuid()
        and descriptor_status.st_nlink == 1
        and atomic_file_identity(descriptor_status) == path_identity
        and path_identity == write.temporary_identity
    )
    if not trusted:
        raise OSError("untrusted atomic temporary file")


def remove_atomic_temporary(
    write: AtomicWrite,
    primary_error: BaseException | None,
    deadline: float | None = None,
    label: str = "atomic temporary cleanup",
) -> None:
    try:
        identity = atomic_entry_identity(
            write, write.temporary_name, "atomic temporary file", missing=True
        )
    except OSError as error:
        identity_error = OSError("atomic temporary cleanup identity changed")
        if primary_error is None:
            raise identity_error from error
        append_error_detail(primary_error, safe_exception_text(identity_error))
        return
    if identity is None or write.cleanup_identity is None:
        return
    if identity != write.cleanup_identity:
        cleanup_error = OSError("atomic temporary cleanup identity changed")
        if primary_error is None:
            raise cleanup_error
        append_error_detail(primary_error, safe_exception_text(cleanup_error))
        return
    try:
        os.unlink(
            write.temporary_name,
            dir_fd=descriptor_number(write.directory_descriptor),
        )
        sync_atomic_directory(write, deadline, label)
    except BaseException as cleanup_error:
        if primary_error is None:
            raise
        append_secondary_error(
            primary_error, "atomic temporary cleanup failed", cleanup_error
        )


def close_atomic_write(
    write: AtomicWrite,
    primary_error: BaseException | None,
    deadline: float | None = None,
    label: str = "atomic write",
) -> None:
    first_error = primary_error
    try:
        close_atomic_descriptors((write.descriptor,), None)
    except BaseException as error:
        if first_error is None:
            first_error = error
        else:
            append_secondary_error(first_error, "atomic descriptor close failed", error)
    try:
        validate_atomic_directory(write)
    except BaseException as error:
        if write.cleanup_identity != write.temporary_identity:
            write.cleanup_identity = None
        if first_error is None:
            first_error = error
        else:
            append_secondary_error(first_error, "atomic directory changed", error)
    try:
        remove_atomic_temporary(write, first_error, deadline, f"{label} cleanup")
    except BaseException as error:
        if first_error is None:
            first_error = error
        else:
            append_secondary_error(
                first_error, "atomic temporary cleanup failed", error
            )
    try:
        validate_atomic_directory(write)
    except BaseException as error:
        if first_error is None:
            first_error = error
        else:
            append_secondary_error(first_error, "atomic directory changed", error)
    close_atomic_descriptors((write.directory_descriptor,), first_error)
    if primary_error is None and first_error is not None:
        raise first_error


def open_atomic_write(path: Path, temporary: Path | None = None) -> AtomicWrite:
    temporary = temporary or atomic_temporary_path(path)
    destination, candidate = validated_atomic_paths(path, temporary)
    directory_descriptor = open_atomic_directory(destination.parent)
    owned_descriptors = [directory_descriptor]
    flags = os.O_RDWR | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    try:
        directory_identity = atomic_file_identity(
            os.fstat(descriptor_number(directory_descriptor))
        )
        placeholder = AtomicWrite(
            destination, candidate, -1, directory_descriptor,
            directory_identity, destination.name, candidate.name,
            None, (-1, -1), None,
        )
        destination_identity = atomic_destination_identity(placeholder)
        if atomic_entry_exists(placeholder, candidate.name):
            raise OSError("atomic temporary path already exists")
        descriptor = interruption_safe_call(
            lambda: prepend_atomic_descriptor(
                owned_descriptors,
                acquire_open_descriptor(
                    candidate.name,
                    flags,
                    0o600,
                    directory_descriptor=descriptor_number(directory_descriptor),
                ),
            )
        )
        temporary_identity = atomic_file_identity(
            os.fstat(descriptor_number(descriptor))
        )
        write = AtomicWrite(
            destination, candidate, descriptor, directory_descriptor,
            directory_identity, destination.name, candidate.name,
            destination_identity, temporary_identity, temporary_identity,
        )
    except BaseException as error:
        close_atomic_descriptors(owned_descriptors, error)
        raise
    try:
        validate_atomic_temporary_file(write)
        validate_atomic_directory(write)
    except BaseException as error:
        close_atomic_write(write, error)
        raise
    return write


def transfer_atomic_stream(duplicate: DirectDescriptorOwner) -> BinaryIO:
    stream = os.fdopen(duplicate.fileno(), "wb")
    duplicate.disarm_alias(stream.fileno())
    return stream


def open_atomic_stream(descriptor: OwnedDescriptor) -> BinaryIO:
    duplicate = interruption_safe_call(
        lambda: DirectDescriptorOwner(
            acquire_duplicate_descriptor(descriptor_number(descriptor))
        )
    )
    try:
        return interruption_safe_call(lambda: transfer_atomic_stream(duplicate))
    except BaseException as error:
        complete_owned_cleanup(
            [("atomic duplicate close failed", duplicate.close)], error
        )
        raise


def write_atomic_descriptor(descriptor: OwnedDescriptor, content: bytes) -> None:
    stream = interruption_safe_call(lambda: open_atomic_stream(descriptor))
    primary_error: BaseException | None = None
    try:
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
    except BaseException as error:
        primary_error = error
        raise
    finally:
        try:
            stream.close()
        except BaseException as close_error:
            if primary_error is None:
                raise
            append_secondary_error(primary_error, "atomic stream close failed", close_error)


def rename_atomic_entries(
    write: AtomicWrite, source: str, destination: str, flags: int
) -> None:
    validate_atomic_rename_entries(write, source, destination)
    if sys.platform != "darwin" or not hasattr(LIBSYSTEM, "renameatx_np"):
        raise OSError(errno.ENOTSUP, "secure atomic replacement unavailable")
    result = LIBSYSTEM.renameatx_np(
        descriptor_number(write.directory_descriptor),
        os.fsencode(source),
        descriptor_number(write.directory_descriptor),
        os.fsencode(destination),
        flags,
    )
    if result != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def validate_atomic_rename_entries(
    write: AtomicWrite, source: str, destination: str
) -> None:
    if source == write.temporary_name and destination == write.destination_name:
        source_identity = write.temporary_identity
        destination_identity = write.destination_identity
    elif source == write.destination_name and destination == write.temporary_name:
        source_identity = write.temporary_identity
        destination_identity = write.destination_identity
    else:
        raise OSError("invalid atomic replacement operation")
    if atomic_raw_identity(write, source) != source_identity:
        raise OSError("atomic replacement source identity changed")
    if atomic_raw_identity(write, destination) != destination_identity:
        raise OSError("atomic replacement destination identity changed")


def rollback_atomic_install(
    write: AtomicWrite,
    had_destination: bool,
    deadline: float | None = None,
    label: str = "atomic replacement rollback",
) -> None:
    write.cleanup_identity = None
    installed = atomic_raw_identity(write, write.destination_name)
    displaced = atomic_raw_identity(write, write.temporary_name)
    if had_destination:
        if (
            installed != write.temporary_identity
            or displaced != write.destination_identity
        ):
            raise OSError("atomic replacement rollback identity changed")
        rename_atomic_entries(
            write, write.destination_name, write.temporary_name,
            RENAME_SWAP | RENAME_NOFOLLOW_ANY,
        )
    else:
        if installed != write.temporary_identity or displaced is not None:
            raise OSError("atomic replacement rollback identity changed")
        rename_atomic_entries(
            write, write.destination_name, write.temporary_name,
            RENAME_EXCL | RENAME_NOFOLLOW_ANY,
        )
    try:
        restored = atomic_raw_identity(write, write.destination_name)
        retained = atomic_raw_identity(write, write.temporary_name)
        if restored != write.destination_identity or retained != write.temporary_identity:
            raise OSError("atomic replacement rollback failed")
    except BaseException as error:
        acknowledge_atomic_namespace(write, error, label, deadline)
        raise
    write.cleanup_identity = write.temporary_identity
    sync_atomic_directory(write, deadline, label)


def verify_atomic_install(write: AtomicWrite, had_destination: bool) -> None:
    installed = atomic_entry_identity(
        write, write.destination_name, "atomic destination"
    )
    if installed != write.temporary_identity:
        raise OSError("atomic replacement installed unexpected file")
    displaced = atomic_entry_identity(
        write, write.temporary_name, "atomic displaced file", missing=True
    )
    expected = write.destination_identity if had_destination else None
    if displaced != expected:
        raise OSError("atomic replacement displaced unexpected file")
    write.cleanup_identity = displaced


def commit_atomic_write(
    write: AtomicWrite,
    deadline: float | None = None,
    label: str = "atomic replacement",
) -> None:
    validate_atomic_directory(write)
    if atomic_destination_identity(write) != write.destination_identity:
        raise OSError("atomic destination changed before replacement")
    validate_atomic_temporary_file(write)
    had_destination = write.destination_identity is not None
    flags = RENAME_SWAP if had_destination else RENAME_EXCL
    try:
        rename_atomic_entries(
            write, write.temporary_name, write.destination_name,
            flags | RENAME_NOFOLLOW_ANY,
        )
    except BaseException as error:
        acknowledge_atomic_namespace(write, error, label, deadline)
        raise
    try:
        verify_atomic_install(write, had_destination)
        validate_atomic_directory(write)
        sync_atomic_directory(write, deadline, label)
        validate_atomic_directory(write)
    except BaseException as error:
        try:
            rollback_atomic_install(write, had_destination, deadline, f"{label} rollback")
        except BaseException as rollback_error:
            append_secondary_error(
                error, "atomic replacement rollback failed", rollback_error
            )
            acknowledge_atomic_namespace(
                write, error, f"{label} failure", deadline
            )
        raise


def write_atomic_bytes(
    path: Path, content: bytes, temporary: Path | None = None
) -> None:
    write = open_atomic_write(path, temporary)
    primary_error: BaseException | None = None
    try:
        write_atomic_descriptor(write.descriptor, content)
        commit_atomic_write(write)
    except BaseException as error:
        primary_error = error
        raise
    finally:
        close_atomic_write(write, primary_error)


def write_atomic_json(path: Path, value: object) -> None:
    content = json.dumps(value, sort_keys=True).encode("utf-8")
    write_atomic_bytes(path, content)


def identity_payload(identity: ProcessIdentity) -> dict[str, object]:
    return {
        "pid": identity.pid,
        "started_at": list(identity.started_at),
        "audit_token": list(identity.audit_token) if identity.audit_token else None,
    }


def await_containment_acknowledgement(
    path: Path, token: str, coalition_id: int
) -> None:
    expected = {"token": token, "resource_coalition_id": coalition_id}
    deadline = time.monotonic() + CONTAINMENT_HANDSHAKE_SECONDS
    while time.monotonic() < deadline:
        try:
            payload = json.loads(path.read_text(encoding="utf-8"))
        except FileNotFoundError:
            time.sleep(DESCENDANT_POLL_SECONDS)
            continue
        except (OSError, json.JSONDecodeError) as error:
            raise SimulatorLifecycleError("invalid containment acknowledgement") from error
        if payload != expected:
            raise SimulatorLifecycleError("forged containment acknowledgement")
        return
    raise SimulatorLifecycleError("containment acknowledgement unavailable")


def deny_launchd_job_creation() -> None:
    if LIBSANDBOX is None:
        raise SimulatorLifecycleError("Darwin launchd delegation guard is unavailable")
    error = ctypes.c_char_p()
    result = LIBSANDBOX.sandbox_init(
        LAUNCHD_DELEGATION_SANDBOX, 0, ctypes.byref(error)
    )
    if result == 0:
        return
    detail = error.value.decode("utf-8", errors="replace") if error.value else "unknown error"
    if error.value:
        LIBSANDBOX.sandbox_free_error(error)
    raise SimulatorLifecycleError(f"launchd delegation guard failed: {detail}")


def contained_child(
    status_path: Path,
    identity_path: Path,
    coalition_path: Path,
    acknowledgement_path: Path,
    acknowledgement_token: str,
    combine_stderr: bool,
    command: list[str],
) -> int:
    try:
        wrapper_identity = process_identity(os.getpid())
        if wrapper_identity is None:
            raise SimulatorLifecycleError("contained wrapper identity unavailable")
        coalition_id = resource_coalition_id(os.getpid())
        if coalition_id is None:
            raise SimulatorLifecycleError("contained coalition identity unavailable")
        write_atomic_json(
            coalition_path,
            {
                "resource_coalition_id": coalition_id,
                "wrapper": identity_payload(wrapper_identity),
            },
        )
        await_containment_acknowledgement(
            acknowledgement_path, acknowledgement_token, coalition_id
        )
        deny_launchd_job_creation()
        process = subprocess.Popen(
            command,
            stderr=subprocess.STDOUT if combine_stderr else None,
            start_new_session=True,
        )
        identity = process_identity(process.pid)
        if identity is None:
            raise SimulatorLifecycleError("contained command identity unavailable")
        write_atomic_json(identity_path, identity_payload(identity))
        returncode = process.wait()
        write_atomic_json(status_path, {"returncode": returncode})
        return returncode
    except (OSError, SimulatorLifecycleError) as error:
        write_atomic_json(status_path, {"error": safe_exception_text(error)})
        return PRETEST_INFRASTRUCTURE_FAILURE


def direct_child_process_ids(parent_pid: int) -> list[int]:
    if LIBPROC is None:
        records = (process_record(int(path.name)) for path in Path("/proc").glob("[0-9]*"))
        return [record[0].pid for record in records if record is not None and record[1] == parent_pid]
    capacity = 16
    while True:
        values = (ctypes.c_int * capacity)()
        count = LIBPROC.proc_listchildpids(parent_pid, values, ctypes.sizeof(values))
        if count < 0:
            raise SimulatorLifecycleError("direct child process census failed")
        if count < capacity:
            return [pid for pid in values[:count] if pid > 0]
        capacity *= 2


def direct_message_bytes(sequence: int, payload: dict[str, object]) -> bytes:
    return json.dumps(
        {"payload": payload, "sequence": sequence},
        separators=(",", ":"),
        sort_keys=True,
    ).encode("utf-8")


def direct_job_marker(key: bytes) -> str:
    return hmac.new(key, DIRECT_JOB_ENVIRONMENT.encode(), hashlib.sha256).hexdigest()


def write_direct_message(
    descriptor: int, key: bytes, sequence: int, payload: dict[str, object]
) -> None:
    authenticated = direct_message_bytes(sequence, payload)
    message = {
        "mac": hmac.new(key, authenticated, hashlib.sha256).hexdigest(),
        "payload": payload,
        "sequence": sequence,
    }
    content = json.dumps(message, separators=(",", ":"), sort_keys=True).encode()
    os.write(descriptor, content + b"\n")


def report_direct_event(
    reporter: DirectReporter, payload: dict[str, object]
) -> None:
    event = payload.get("event")
    if reporter.failure_sent or (reporter.status_sent and event != "descendant"):
        raise SimulatorLifecycleError("direct channel event follows terminal event")
    reporter.sequence += 1
    write_direct_message(reporter.descriptor, reporter.key, reporter.sequence, payload)
    reporter.status_sent = event == "status" or reporter.status_sent
    reporter.failure_sent = event == "error" or reporter.failure_sent


def read_direct_key(descriptor: int) -> bytes:
    content = bytearray()
    while len(content) < DIRECT_CHANNEL_KEY_BYTES:
        chunk = os.read(descriptor, DIRECT_CHANNEL_KEY_BYTES - len(content))
        if not chunk:
            break
        content.extend(chunk)
    if len(content) != DIRECT_CHANNEL_KEY_BYTES:
        raise SimulatorLifecycleError("direct channel key unavailable")
    return bytes(content)


def direct_wrapper_acknowledgement(identity: ProcessIdentity) -> bytes:
    payload = identity_payload(identity)
    return json.dumps(payload, separators=(",", ":"), sort_keys=True).encode() + b"\n"


def write_direct_wrapper_acknowledgement(
    descriptor: int, identity: ProcessIdentity
) -> None:
    content = direct_wrapper_acknowledgement(identity)
    if os.write(descriptor, content) != len(content):
        raise SimulatorLifecycleError("direct wrapper acknowledgement unavailable")


def read_direct_wrapper_acknowledgement(
    descriptor: int, deadline: float
) -> ProcessIdentity:
    content = bytearray()
    while time.monotonic() < deadline:
        ready, _, _ = select.select(
            [descriptor], [], [], bounded_wait(deadline, DESCENDANT_POLL_SECONDS)
        )
        if not ready:
            continue
        chunk = os.read(descriptor, DIRECT_CHANNEL_LIMIT_BYTES + 1 - len(content))
        if not chunk:
            break
        content.extend(chunk)
        if len(content) > DIRECT_CHANNEL_LIMIT_BYTES:
            raise SimulatorLifecycleError("invalid direct wrapper acknowledgement")
        if b"\n" not in content:
            continue
        frame, trailing = content.split(b"\n", 1)
        if not frame or trailing:
            raise SimulatorLifecycleError("invalid direct wrapper acknowledgement")
        try:
            payload = json.loads(frame)
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise SimulatorLifecycleError(
                "invalid direct wrapper acknowledgement"
            ) from error
        if not isinstance(payload, dict) or set(payload) != {
            "pid",
            "started_at",
            "audit_token",
        }:
            raise SimulatorLifecycleError("invalid direct wrapper acknowledgement")
        return process_identity_from_payload(
            payload, "direct wrapper acknowledgement"
        )
    raise SimulatorLifecycleError("direct wrapper acknowledgement unavailable")


def configure_direct_subreaper() -> None:
    if not sys.platform.startswith("linux"):
        return
    library = ctypes.CDLL(None, use_errno=True)
    if library.prctl(36, 1, 0, 0, 0) != 0:
        detail = os.strerror(ctypes.get_errno())
        raise SimulatorLifecycleError(f"direct subreaper unavailable: {detail}")


def await_direct_process_identity(pid: int, deadline: float) -> ProcessIdentity:
    def inspect() -> ProcessIdentity | None:
        while time.monotonic() < deadline:
            identity = direct_wrapper_process_identity(pid)
            if identity is not None:
                return identity
            time.sleep(bounded_wait(deadline, DESCENDANT_POLL_SECONDS))
        return None

    identity = deadline_call(
        inspect, deadline, "direct wrapper identity deadline expired"
    )
    if identity is None:
        raise SimulatorLifecycleError("direct wrapper process identity unavailable")
    return identity


def direct_child_identity(
    parent: ProcessIdentity, pid: int
) -> ProcessIdentity | None:
    if LIBPROC is not None:
        return darwin_direct_child_identity(parent, pid)
    first = direct_process_record(pid)
    if first is None or first[1] != parent.pid:
        return None
    second = direct_process_record(pid)
    if second is None or second[1] != parent.pid:
        return None
    return second[0] if same_direct_process(first[0], second[0]) else None


def darwin_direct_child_identity(
    parent: ProcessIdentity, pid: int
) -> ProcessIdentity | None:
    current = direct_process_identity(parent.pid)
    first = direct_process_identity(pid)
    first_children = direct_child_process_ids(parent.pid)
    second_children = direct_child_process_ids(parent.pid)
    second = direct_process_identity(pid)
    final_parent = direct_process_identity(parent.pid)
    if (
        current is None
        or final_parent is None
        or current != parent
        or final_parent != parent
        or pid not in first_children
        or pid not in second_children
        or first is None
        or first != second
    ):
        return None
    return second


def observed_direct_children(parent: ProcessIdentity) -> set[ProcessIdentity]:
    current = direct_process_identity(parent.pid)
    if current is None or not same_direct_process(current, parent):
        return set()
    process_ids = direct_child_process_ids(parent.pid)
    current = direct_process_identity(parent.pid)
    if current is None or not same_direct_process(current, parent):
        return set()
    children = {
        identity
        for pid in process_ids
        if (identity := direct_child_identity(parent, pid)) is not None
    }
    current = direct_process_identity(parent.pid)
    return children if current is not None and same_direct_process(current, parent) else set()


def direct_target_identity(
    process: subprocess.Popen[bytes],
    wrapper: ProcessIdentity,
    peer_descriptor: int,
    deadline: float | None = None,
) -> ProcessIdentity:
    if LIBPROC is not None:
        return darwin_direct_target_identity(
            process, wrapper, peer_descriptor, deadline
        )
    current = direct_process_identity(wrapper.pid)
    if current is None or not same_direct_process(current, wrapper):
        raise SimulatorLifecycleError("direct wrapper identity changed")
    record = direct_process_record(process.pid)
    if record is None or record[1] != wrapper.pid:
        raise SimulatorLifecycleError("direct target ancestry unavailable")
    identity = record[0]
    current = direct_process_identity(wrapper.pid)
    if current is None or not same_direct_process(current, wrapper):
        raise SimulatorLifecycleError("direct wrapper identity changed")
    return identity


def darwin_direct_target_identity(
    process: subprocess.Popen[bytes],
    wrapper: ProcessIdentity,
    peer_descriptor: int,
    deadline: float | None,
) -> ProcessIdentity:
    current = direct_process_identity(wrapper.pid)
    if current is None or not peer_identity_covers_exec_report(wrapper, current):
        raise SimulatorLifecycleError("direct wrapper identity changed")
    if process.poll() is not None:
        raise SimulatorLifecycleError("direct target ancestry unavailable")
    identity = bounded_peer_process_identity(
        peer_descriptor, process.pid, deadline
    )
    if identity is None or process.poll() is not None:
        raise SimulatorLifecycleError("direct target ancestry unavailable")
    current = direct_process_identity(wrapper.pid)
    if current is None or not peer_identity_covers_exec_report(wrapper, current):
        raise SimulatorLifecycleError("direct wrapper identity changed")
    return identity


def observe_direct_descendants(
    identities: set[ProcessIdentity],
) -> set[ProcessIdentity]:
    observed = set(identities)
    pending = list(identities)
    while pending:
        parent = pending.pop()
        for identity in observed_direct_children(parent):
            if identity not in observed:
                observed.add(identity)
                pending.append(identity)
    return observed


def reap_direct_orphans(target_pid: int) -> None:
    if not sys.platform.startswith("linux"):
        return
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return
        if pid <= 0:
            return
        if pid == target_pid:
            raise SimulatorLifecycleError("direct target reaped outside Popen")


# The direct target connects to both rendezvous sockets, waits for its
# acknowledgement, turns on exec tracing and execs the command. It runs the
# short program below instead of the runner. The wrapper already starts the
# runner once, and a second whole-runner start in every direct job spent the
# launchctl and lifecycle budgets under load (R54-APB10). Execs are traced
# where the runner loads libproc, which is Darwin. Process exit closes the
# descriptors on every failure path.
DIRECT_TARGET_PROGRAM = f"""\
import os
import select
import socket
import sys


def fail(detail):
    print(detail, file=sys.stderr)
    raise SystemExit({PRETEST_INFRASTRUCTURE_FAILURE})


def os_error_text(error):
    if type(error.errno) is not int or type(error.strerror) is not str:
        if len(error.args) == 1 and type(error.args[0]) is str:
            return error.args[0]
        return type(error).__name__ + " raised without safe detail"
    detail = "[Errno %d] %s" % (error.errno, error.strerror)
    if type(error.filename) is str:
        return detail + ": " + error.filename
    return detail


def connect(path):
    peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        peer.connect(path)
    except BaseException:
        peer.close()
        raise
    return peer.detach()


def trace_execs():
    import ctypes

    system = ctypes.CDLL(None, use_errno=True)
    system.ptrace.argtypes = [
        ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int
    ]
    system.ptrace.restype = ctypes.c_int
    ctypes.set_errno(0)
    if system.ptrace({PT_TRACE_ME}, 0, None, 0) != 0:
        detail = os.strerror(ctypes.get_errno())
        fail("direct target exec tracing unavailable: " + detail)


gate_text = sys.argv[1] if len(sys.argv) > 1 else ""
if len(sys.argv) < 6 or sys.argv[4] != "--" or not (
    gate_text == "-1" or gate_text.isdigit()
):
    fail("invalid direct-target arguments")
gate, command = int(gate_text), sys.argv[5:]
try:
    peers = [connect(path) for path in sys.argv[2:4]]
    for peer in peers:
        os.set_inheritable(peer, True)
    acknowledgement = peers[0] if gate < 0 else gate
    ready, _, _ = select.select(
        [acknowledgement], [], [], {CONTAINMENT_HANDSHAKE_SECONDS}
    )
    if not ready or os.read(acknowledgement, 1) != b"1":
        fail("direct target acknowledgement unavailable")
    if gate >= 0:
        os.close(gate)
    if sys.platform == "darwin":
        trace_execs()
    os.execvp(command[0], command)
except OSError as error:
    fail(os_error_text(error))
"""


def direct_target_arguments(
    gate_descriptor: int,
    parent_socket_path: str,
    wrapper_socket_path: str,
    command: list[str],
) -> list[str]:
    return isolated_child_command(
        DIRECT_TARGET_PROGRAM,
        str(gate_descriptor),
        parent_socket_path,
        wrapper_socket_path,
        "--",
        *command,
    )


def direct_target_environment(marker: str | None) -> dict[str, str] | None:
    if marker is None:
        return None
    environment = os.environ.copy()
    environment[DIRECT_JOB_ENVIRONMENT] = marker
    return environment


def spawn_gated_direct_target(
    command: list[str], wrapper: ProcessIdentity, reporter: DirectReporter,
    parent_socket_path: str, wrapper_socket_path: str,
    marker: str | None = None,
) -> tuple[subprocess.Popen[bytes], ProcessIdentity, DirectPeer]:
    resources = DirectSpawnResources()
    gate_read = gate_write = -1
    peer: DirectPeer = -1
    try:
        if LIBPROC is None:
            gate_read, gate_write = acquire_direct_pipe(resources)
        listener_descriptor = acquire_direct_listener(
            resources, Path(wrapper_socket_path)
        )
        arguments = direct_target_arguments(
            gate_read, parent_socket_path, wrapper_socket_path, command
        )
        process = subprocess.Popen(
            arguments,
            env=direct_target_environment(marker),
            pass_fds=(gate_read,) if gate_read >= 0 else (),
            start_new_session=True,
        )
        resources.process = process
        if gate_read >= 0:
            close_direct_descriptor(resources.descriptors, gate_read)
            gate_read = -1
        # Wrapper-internal rendezvous shares the parent await_direct_identity
        # budget; 4s converts slow-host load into false handshake timeouts.
        handshake_by = time.monotonic() + DIRECT_WRAPPER_HANDSHAKE_SECONDS
        peer = owned_direct_peer(
            accept_direct_peer(listener_descriptor, handshake_by)
        )
        close_direct_descriptor(resources.descriptors, listener_descriptor)
        identity = direct_target_identity(
            process, wrapper, direct_descriptor(peer), handshake_by
        )
        report_direct_event(
            reporter, {"event": "target", "identity": identity_payload(identity)}
        )
        if gate_write >= 0:
            os.write(gate_write, b"1")
            close_direct_descriptor(resources.descriptors, gate_write)
            gate_write = -1
        resources.process = None
        return process, identity, peer
    except BaseException as error:
        close_direct_peer_owner(
            peer, error, "direct target identity cleanup error: peer close failed"
        )
        append_direct_spawn_cleanup(error, cleanup_direct_spawn(resources, None))
        raise


def refresh_direct_target_identity(
    process: subprocess.Popen[bytes],
    reporter: DirectReporter,
    previous: ProcessIdentity,
    unavailable_message: str,
    peer_descriptor: int,
) -> ProcessIdentity:
    current = (
        stable_darwin_peer_identity(peer_descriptor, process.pid)
        if LIBPROC is not None
        else direct_process_identity(process.pid)
    )
    if current is None:
        raise SimulatorLifecycleError(unavailable_message)
    if not same_direct_process(current, previous):
        raise SimulatorLifecycleError("direct target identity changed")
    if current == previous:
        return previous
    validate_direct_target_transition(previous, current)
    report_direct_event(
        reporter, {"event": "target-exec", "identity": identity_payload(current)}
    )
    return current


def continue_direct_target(pid: int, requested: int) -> None:
    ctypes.set_errno(0)
    address = ctypes.c_void_p(1)
    if LIBSYSTEM.ptrace(PT_CONTINUE, pid, address, requested) != 0:
        detail = os.strerror(ctypes.get_errno())
        raise SimulatorLifecycleError(f"direct target tracing continuation failed: {detail}")


def darwin_direct_target_state(
    process: subprocess.Popen[bytes],
) -> tuple[int | None, bool]:
    flags = os.WSTOPPED | os.WEXITED | os.WNOHANG | os.WNOWAIT
    event = os.waitid(os.P_PID, process.pid, flags)
    if event is None:
        return None, False
    terminal_codes = (os.CLD_EXITED, os.CLD_KILLED, os.CLD_DUMPED)
    if event.si_code in terminal_codes:
        return None, True
    if event.si_code not in (os.CLD_STOPPED, os.CLD_TRAPPED):
        raise SimulatorLifecycleError("invalid direct target tracing state")
    waited_pid, status = os.waitpid(process.pid, os.WUNTRACED | os.WNOHANG)
    if waited_pid != process.pid or not os.WIFSTOPPED(status):
        raise SimulatorLifecycleError("direct target tracing stop unavailable")
    return os.WSTOPSIG(status), False


def observe_darwin_target_state(
    process: subprocess.Popen[bytes],
    reporter: DirectReporter,
    identity: ProcessIdentity,
    exec_observed: bool,
    peer_descriptor: int,
) -> tuple[ProcessIdentity, bool, bool]:
    stopped_signal, target_exited = darwin_direct_target_state(process)
    if target_exited and not exec_observed:
        previous = identity
        identity = refresh_direct_target_identity(
            process,
            reporter,
            identity,
            "exited direct target identity unavailable",
            peer_descriptor,
        )
        exec_observed = identity != previous
    if target_exited:
        if not exec_observed:
            raise SimulatorLifecycleError("direct target exec identity unavailable")
        return identity, True, exec_observed
    if stopped_signal is None:
        return identity, False, exec_observed
    previous = identity
    identity = refresh_direct_target_identity(
        process,
        reporter,
        identity,
        "stopped direct target identity unavailable",
        peer_descriptor,
    )
    transitioned = identity != previous
    continue_direct_target(process.pid, 0 if transitioned else stopped_signal)
    return identity, False, exec_observed or transitioned


def direct_parent_released(parent: DirectParentLink) -> bool:
    if os.getppid() != parent.pid or direct_descriptor(parent.control_peer) < 0:
        return True
    return direct_peer_closed(parent.control_peer)


def await_direct_release(parent: DirectParentLink) -> None:
    # A failed wrapper still waits for its runner to kill it, but only while
    # that runner can: an orphaned wrapper exits instead of pausing forever.
    while not direct_parent_released(parent):
        time.sleep(DIRECT_PARENT_POLL_SECONDS)


def stop_released_direct_target(
    process: subprocess.Popen[bytes],
    wrapper: ProcessIdentity,
    observed: set[ProcessIdentity],
) -> None:
    # No runner remains to escalate or census. Recount first: a report write
    # that failed mid-census dropped what it had just found, and descendants
    # reparent away from the target once it dies. Kill the target's session
    # group while its unreaped pid still reserves that group id, then every
    # observed descendant by identity, since those may have left the group.
    # Identities seen before an exec carry a stale audit token, so the signal
    # re-reads them.
    try:
        observed = observe_direct_descendants(observed)
    finally:
        if process.returncode is None:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                # Darwin answers EPERM, not ESRCH, when the group's only
                # member is the exited but unreaped target. Descendants that
                # left the group still get the identity kills below.
                pass
        deadline = time.monotonic() + DIRECT_IDENTITY_READ_SECONDS
        for descendant in observed - {wrapper}:
            signal_direct_identity(descendant, signal.SIGKILL, deadline)


def direct_target_returncode(
    process: subprocess.Popen[bytes], status_sent: bool, target_exited: bool
) -> int | None:
    if status_sent:
        return None
    if LIBPROC is None:
        return process.poll()
    if not target_exited:
        return None
    returncode = process.poll()
    if returncode is None:
        raise SimulatorLifecycleError("direct target status unavailable")
    return returncode


def monitor_direct_command(
    process: subprocess.Popen[bytes],
    wrapper: ProcessIdentity,
    reporter: DirectReporter,
    identity: ProcessIdentity,
    marker: str | None,
    peer_descriptor: int,
    parent: DirectParentLink,
) -> None:
    observed = {wrapper, identity}
    try:
        poll_direct_command(
            process, reporter, identity, marker, peer_descriptor, parent, observed
        )
    except BaseException as error:
        # A runner killed between polls breaks the event pipe first, so the
        # failed write can be the first sign of release. A live runner still
        # gets the error and owns cleanup.
        try:
            if direct_parent_released(parent):
                stop_released_direct_target(process, wrapper, observed)
        except BaseException as stop_error:
            append_secondary_error(
                error, "released direct target stop failed", stop_error
            )
        raise
    stop_released_direct_target(process, wrapper, observed)


def poll_direct_command(
    process: subprocess.Popen[bytes],
    reporter: DirectReporter,
    identity: ProcessIdentity,
    marker: str | None,
    peer_descriptor: int,
    parent: DirectParentLink,
    observed: set[ProcessIdentity],
) -> None:
    target_exec_observed = False
    status_sent = False
    while True:
        target_exited = False
        if LIBPROC is not None and not status_sent:
            previous = identity
            identity, target_exited, target_exec_observed = observe_darwin_target_state(
                process,
                reporter,
                identity,
                target_exec_observed,
                peer_descriptor,
            )
            if identity != previous:
                observed.add(identity)
        observed |= report_observed_direct_descendants(
            observed, target_exited, marker, reporter
        )
        returncode = direct_target_returncode(process, status_sent, target_exited)
        if returncode is not None:
            report_direct_event(
                reporter, {"event": "status", "returncode": returncode}
            )
            status_sent = True
        if status_sent:
            reap_direct_orphans(process.pid)
        if direct_parent_released(parent):
            return
        time.sleep(DESCENDANT_POLL_SECONDS)


def report_new_direct_descendants(
    reporter: DirectReporter,
    observed: set[ProcessIdentity],
    updated: set[ProcessIdentity],
) -> None:
    for descendant in sorted(updated - observed, key=lambda item: item.pid):
        report_direct_event(
            reporter,
            {"event": "descendant", "identity": identity_payload(descendant)},
        )


def report_observed_direct_descendants(
    observed: set[ProcessIdentity],
    target_exited: bool,
    marker: str | None,
    reporter: DirectReporter,
) -> set[ProcessIdentity]:
    updated = observe_direct_descendants(observed)
    marked: set[ProcessIdentity] = set()
    try:
        if target_exited and marker is not None:
            deadline = time.monotonic() + DIRECT_MARKER_CENSUS_SECONDS
            updated |= inspect_marked_darwin_processes(marker, deadline, marked)
    except BaseException as error:
        updated |= marked.copy()
        try:
            report_new_direct_descendants(reporter, observed, updated)
        except BaseException as report_error:
            append_secondary_error(error, "partial marker report failed", report_error)
            raise
        if isinstance(error, Exception):
            # Marker census is a full-system libproc scan; readiness probes
            # contain nothing of ours, so a census timeout under load must not
            # fail command start. Keep ppid-chain plus partial hits and swallow.
            return updated
        raise
    report_new_direct_descendants(reporter, observed, updated)
    return updated


def run_gated_direct_target(
    process: subprocess.Popen[bytes],
    wrapper: ProcessIdentity,
    reporter: DirectReporter,
    target: ProcessIdentity,
    marker: str | None,
    peer: DirectPeer,
    parent: DirectParentLink,
) -> None:
    primary_error: BaseException | None = None
    try:
        # Cleanup escalates SIGINFO/SIGINT/SIGTERM to the target only. SIGTERM
        # stays fatal here so an operator can stop a stray wrapper.
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        if hasattr(signal, "SIGINFO"):
            signal.signal(signal.SIGINFO, signal.SIG_IGN)
        monitor_direct_command(
            process, wrapper, reporter, target, marker, direct_descriptor(peer), parent
        )
    except BaseException as error:
        primary_error = error
        raise
    finally:
        close_direct_peer_owner(
            peer,
            primary_error,
            "direct target identity cleanup error: peer close failed",
        )


def authenticate_direct_wrapper(
    reporter: DirectReporter, acknowledgement_descriptor: int
) -> ProcessIdentity:
    primary_error: BaseException | None = None
    try:
        configure_direct_subreaper()
        darwin_identity_required = LIBPROC is not None
        if not darwin_identity_required:
            identity_deadline = time.monotonic() + CONTAINMENT_HANDSHAKE_SECONDS / 2
            identity = await_direct_process_identity(os.getpid(), identity_deadline)
            report_direct_event(
                reporter, {"event": "wrapper", "identity": identity_payload(identity)}
            )
            ready, _, _ = select.select(
                [acknowledgement_descriptor], [], [], DIRECT_WRAPPER_HANDSHAKE_SECONDS
            )
            if not ready or os.read(acknowledgement_descriptor, 1) != b"1":
                raise SimulatorLifecycleError(
                    "direct wrapper acknowledgement unavailable"
                )
        else:
            report_direct_event(reporter, {"event": "wrapper"})
            deadline = time.monotonic() + DIRECT_WRAPPER_HANDSHAKE_SECONDS
            identity = read_direct_wrapper_acknowledgement(
                acknowledgement_descriptor, deadline
            )
            if identity.pid != os.getpid() or direct_audit_pid_version(identity) is None:
                raise SimulatorLifecycleError("invalid direct wrapper acknowledgement")
    except BaseException as error:
        primary_error = error
        raise
    finally:
        close_owned_direct_descriptor(
            acknowledgement_descriptor,
            primary_error,
            "direct wrapper acknowledgement cleanup error: acknowledgement close failed",
        )
    return identity


def direct_child(
    event_descriptor: int,
    key_descriptor: int,
    acknowledgement_descriptor: int,
    wrapper_socket_path: str,
    parent_target_socket_path: str,
    wrapper_target_socket_path: str,
    parent_pid: int,
    command: list[str],
) -> int:
    key = b""
    reporter: DirectReporter | None = None
    parent = DirectParentLink(parent_pid, -1)
    try:
        parent = DirectParentLink(
            parent_pid, connect_direct_peer(Path(wrapper_socket_path))
        )
        key = read_direct_key(key_descriptor)
        reporter = DirectReporter(event_descriptor, key)
        os.close(key_descriptor)
        identity = authenticate_direct_wrapper(reporter, acknowledgement_descriptor)
        marker = direct_job_marker(key) if LIBPROC is not None else None
        process, target_identity, target_peer = spawn_gated_direct_target(
            command,
            identity,
            reporter,
            parent_target_socket_path,
            wrapper_target_socket_path,
            marker,
        )
        run_gated_direct_target(
            process, identity, reporter, target_identity, marker, target_peer, parent
        )
        return PRETEST_INFRASTRUCTURE_FAILURE
    except (OSError, SimulatorLifecycleError) as error:
        if reporter is not None and not reporter.status_sent and not reporter.failure_sent:
            try:
                report_direct_event(
                    reporter, {"event": "error", "message": safe_exception_text(error)}
                )
            except OSError:
                return PRETEST_INFRASTRUCTURE_FAILURE
        await_direct_release(parent)
        return PRETEST_INFRASTRUCTURE_FAILURE


def abort_direct_spawn(process: subprocess.Popen[bytes], deadline: float | None) -> None:
    operations: list[tuple[str, Callable[[], object]]] = []
    primary_error: BaseException | None = None
    try:
        running = process.poll() is None
    except BaseException as error:
        primary_error = error
        running = True
    if running:
        operations.append(("direct wrapper kill failed", lambda: kill_process(process)))
    cleanup_by = cleanup_deadline(deadline)
    operations.append(
        (
            "direct wrapper reap failed",
            lambda: reap_process_with_grace(
                process,
                cleanup_by,
                DIRECT_WRAPPER_REAP_SECONDS,
                "direct wrapper setup cleanup deadline expired",
                "direct wrapper setup cleanup timed out",
            ),
        )
    )
    complete_owned_cleanup(operations, primary_error)
    if primary_error is not None:
        raise primary_error


def reap_process_with_grace(
    process: subprocess.Popen[bytes],
    deadline: float,
    maximum: float,
    expired_message: str,
    timeout_message: str,
) -> None:
    timeout = bounded_wait(deadline, maximum)
    budget_expired = timeout <= 0
    if budget_expired:
        timeout = maximum
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired as error:
        running = True
        try:
            running = process.poll() is None
        except BaseException as poll_error:
            append_secondary_error(error, "direct wrapper poll failed", poll_error)
        if running:
            message = expired_message if budget_expired else timeout_message
            raise SimulatorLifecycleError(message) from error
    if budget_expired:
        raise SimulatorLifecycleError(expired_message)


def close_direct_descriptor(descriptors: set[int], descriptor: int) -> None:
    if descriptor not in descriptors:
        return
    descriptors.remove(descriptor)
    os.close(descriptor)


def transfer_direct_descriptor(
    resources: DirectSpawnResources, owner: DirectDescriptorOwner
) -> int:
    descriptor = owner.fileno()
    try:
        resources.descriptors.add(descriptor)
    except BaseException:
        if descriptor in resources.descriptors:
            owner.disarm_alias(descriptor)
        raise
    owner.disarm_alias(descriptor)
    return descriptor


def publish_direct_descriptor(
    resources: DirectSpawnResources, owner: DirectDescriptorOwner
) -> int:
    return interruption_safe_call(
        lambda: transfer_direct_descriptor(resources, owner)
    )


def register_direct_pipe(resources: DirectSpawnResources) -> tuple[int, int]:
    owners = interruption_safe_call(
        lambda: tuple(
            DirectDescriptorOwner(descriptor)
            for descriptor in acquire_pipe_descriptors()
        )
    )
    try:
        descriptors = tuple(
            publish_direct_descriptor(resources, owner) for owner in owners
        )
    except BaseException as error:
        complete_owned_cleanup(
            [("direct pipe close failed", owner.close) for owner in owners], error
        )
        raise
    return cast(tuple[int, int], descriptors)


def acquire_direct_pipe(resources: DirectSpawnResources) -> tuple[int, int]:
    return interruption_safe_call(lambda: register_direct_pipe(resources))


def open_direct_listener(path: Path) -> socket.socket:
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        listener.bind(str(path))
        listener.listen(1)
        listener.setblocking(False)
        return listener
    except BaseException as error:
        complete_owned_cleanup(
            [("direct listener close failed", listener.close)], error
        )
        raise


def duplicate_and_close_direct_socket(
    peer: socket.socket, close_label: str
) -> DirectDescriptorOwner:
    owner: DirectDescriptorOwner | None = None
    try:
        owner = interruption_safe_call(
            lambda: DirectDescriptorOwner(
                acquire_duplicate_descriptor(peer.fileno())
            )
        )
        peer.close()
        return owner
    except BaseException as error:
        operation = peer.close if owner is None else owner.close
        complete_owned_cleanup([(close_label, operation)], error)
        raise


def register_direct_listener(resources: DirectSpawnResources, path: Path) -> int:
    listener = open_direct_listener(path)
    owner = duplicate_and_close_direct_socket(
        listener, "direct listener close failed"
    )
    try:
        return publish_direct_descriptor(resources, owner)
    except BaseException as error:
        complete_owned_cleanup(
            [("direct listener descriptor close failed", owner.close)], error
        )
        raise


def acquire_direct_listener(resources: DirectSpawnResources, path: Path) -> int:
    return interruption_safe_call(lambda: register_direct_listener(resources, path))


def open_direct_peer_owner(path: Path) -> DirectDescriptorOwner:
    peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        peer.connect(str(path))
    except BaseException as error:
        complete_owned_cleanup([("direct peer close failed", peer.close)], error)
        raise
    return duplicate_and_close_direct_socket(peer, "direct peer close failed")


def connect_direct_peer(path: Path) -> DirectDescriptorOwner:
    return interruption_safe_call(lambda: open_direct_peer_owner(path))


def accept_direct_peer(listener_descriptor: int, deadline: float) -> DirectPeer:
    while time.monotonic() < deadline:
        ready, _, _ = select.select(
            [listener_descriptor], [], [], bounded_wait(deadline, DESCENDANT_POLL_SECONDS)
        )
        if ready:
            listener = duplicate_direct_socket(listener_descriptor)
            peer: DirectPeer | None = None
            try:
                peer, _ = listener.accept()
            except BaseException as error:
                complete_owned_cleanup(
                    [("direct listener close failed", listener.close)], error
                )
                raise
            try:
                listener.close()
            except BaseException as error:
                close_direct_peer_owner(
                    peer, error, "accepted peer close failed"
                )
                raise
            return peer
    raise SimulatorLifecycleError("direct peer identity unavailable")


def cleanup_direct_spawn(
    resources: DirectSpawnResources, deadline: float | None
) -> list[str]:
    errors: list[str] = []
    descriptors = sorted(resources.descriptors)
    process = resources.process
    root = resources.root
    resources.descriptors = set()
    resources.process = None
    resources.root = None
    for descriptor in descriptors:
        record_cleanup_failure(
            errors,
            "",
            lambda descriptor=descriptor: os.close(descriptor),
        )
    if process is not None:
        untrack_direct_child(process)
        record_cleanup_failure(
            errors,
            "",
            lambda: abort_direct_spawn(process, deadline),
        )
    if root is not None:
        record_cleanup_failure(errors, "", lambda: shutil.rmtree(root))
    return list(dict.fromkeys(errors))


def exception_arguments(error: BaseException) -> tuple[object, ...]:
    try:
        arguments = BaseException.args.__get__(error, BaseException)
    except BaseException:
        return ()
    return arguments if type(arguments) is tuple else ()


def exception_type_name(error: BaseException) -> str:
    try:
        name = type.__getattribute__(type(error), "__name__")
    except BaseException:
        return "BaseException"
    return name if type(name) is str else "BaseException"


def safe_os_error_text(error: OSError) -> str | None:
    try:
        code = OSError.errno.__get__(error, OSError)
        message = OSError.strerror.__get__(error, OSError)
        filename = OSError.filename.__get__(error, OSError)
    except BaseException:
        return None
    if type(code) is not int or type(message) is not str:
        return None
    detail = f"[Errno {code}] {message}"
    return f"{detail}: {filename}" if type(filename) is str else detail


def safe_exception_text(error: BaseException) -> str:
    try:
        if isinstance(error, OSError):
            os_detail = safe_os_error_text(error)
            if os_detail is not None:
                return os_detail
        arguments = exception_arguments(error)
        if len(arguments) == 1 and type(arguments[0]) is str:
            return arguments[0]
        return f"{exception_type_name(error)} raised without safe detail"
    except BaseException:
        return "BaseException raised without safe detail"


def append_error_detail(error: BaseException, detail: str) -> None:
    try:
        BaseException.add_note(error, detail)
    except BaseException:
        pass


def append_secondary_error(
    primary_error: BaseException, label: str, error: BaseException
) -> None:
    append_error_detail(primary_error, f"{label}: {safe_exception_text(error)}")


def complete_owned_cleanup(
    operations: list[tuple[str, Callable[[], object]]],
    primary_error: BaseException | None = None,
) -> None:
    pending = tuple(operations)
    operations.clear()
    first_error = primary_error
    for label, operation in pending:
        try:
            operation()
        except BaseException as error:
            if first_error is None:
                first_error = error
            else:
                append_secondary_error(first_error, label, error)
    if primary_error is None and first_error is not None:
        raise first_error


def close_owned_direct_descriptors(
    descriptors: list[DirectPeer], primary_error: BaseException | None, label: str
) -> None:
    pending = tuple(descriptors)
    descriptors.clear()
    interruption_safe_call(
        lambda: close_direct_channel_owner_group(pending, primary_error, label)
    )


def close_owned_direct_descriptor(
    descriptor: int, primary_error: BaseException | None, label: str
) -> None:
    descriptors = [descriptor]
    close_owned_direct_descriptors(descriptors, primary_error, label)


def direct_descriptor(owner: DirectDescriptorOwner | DirectPeer) -> int:
    return owner if isinstance(owner, int) else owner.fileno()


def owned_direct_peer(peer: DirectPeer) -> DirectDescriptorOwner | socket.socket:
    return DirectDescriptorOwner(peer) if isinstance(peer, int) else peer


def close_direct_peer_owner(
    peer: DirectPeer, primary_error: BaseException | None, label: str
) -> None:
    if isinstance(peer, int) and peer < 0:
        return
    operation = (lambda: os.close(peer)) if isinstance(peer, int) else peer.close
    complete_owned_cleanup([(label, operation)], primary_error)


def reject_substituted_direct_socket(
    peer: socket.socket,
    duplicate: int,
    borrowed: int,
    primary_error: BaseException | None = None,
) -> None:
    detached: int | None = None
    if primary_error is None:
        try:
            detached = peer.detach()
        except BaseException as error:
            primary_error = error
    if detached is None:
        try:
            detached = DIRECT_SOCKET_TYPE.detach(peer)
        except BaseException as error:
            if primary_error is None:
                primary_error = error
            else:
                append_secondary_error(
                    primary_error, "borrowed direct socket detach failed", error
                )
    descriptors = [duplicate]
    if detached is not None and detached != borrowed:
        descriptors.append(detached)
    operations = [
        (
            "duplicated direct descriptor close failed",
            lambda descriptor=descriptor: os.close(descriptor),
        )
        for descriptor in dict.fromkeys(descriptors)
    ]
    complete_owned_cleanup(operations, primary_error)
    if primary_error is not None:
        raise primary_error
    raise SimulatorLifecycleError("duplicated direct socket ownership unavailable")


def create_duplicated_direct_socket(
    owner: DirectDescriptorOwner, borrowed: int
) -> socket.socket:
    duplicate = owner.fileno()
    try:
        peer = socket.socket(fileno=duplicate)
    except BaseException as error:
        complete_owned_cleanup(
            [("duplicated direct descriptor close failed", owner.close)], error
        )
        raise
    owner.disarm_alias(duplicate)
    try:
        actual_descriptor = peer.fileno()
    except BaseException as error:
        reject_substituted_direct_socket(peer, duplicate, borrowed, error)
    if actual_descriptor != duplicate:
        reject_substituted_direct_socket(peer, duplicate, borrowed)
    return peer


def duplicate_direct_socket(descriptor: int) -> socket.socket:
    duplicate = interruption_safe_call(
        lambda: DirectDescriptorOwner(acquire_duplicate_descriptor(descriptor))
    )
    try:
        return interruption_safe_call(
            lambda owner=duplicate, borrowed=descriptor: create_duplicated_direct_socket(
                owner, borrowed
            )
        )
    except BaseException as primary_error:
        complete_owned_cleanup(
            [("duplicated direct descriptor close failed", duplicate.close)],
            primary_error,
        )
        raise


def kill_process(process: subprocess.Popen[bytes]) -> None:
    try:
        process.kill()
    except ProcessLookupError:
        pass


def report_stderr_error(error: BaseException, prefix: str = "") -> None:
    try:
        print(f"{prefix}{safe_exception_text(error)}", file=sys.stderr)
    except BaseException:
        pass


def append_cleanup_errors(error: BaseException, label: str, errors: list[str]) -> None:
    details = list(dict.fromkeys(errors))
    if details:
        detail = f"{label}: {'; '.join(details)}"
        append_error_detail(error, detail)


def record_cleanup_failure(
    errors: list[str], label: str, operation: Callable[[], object]
) -> None:
    try:
        operation()
    except BaseException as error:
        detail = safe_exception_text(error)
        errors.append(f"{label}: {detail}" if label else detail)


def remove_job_root(root: Path) -> None:
    try:
        shutil.rmtree(root)
    except FileNotFoundError:
        pass


def cleanup_error_text(errors: list[str]) -> str | None:
    details = list(dict.fromkeys(errors))
    return "; ".join(details) if details else None


def append_direct_spawn_cleanup(
    error: BaseException, cleanup_errors: list[str]
) -> None:
    append_cleanup_errors(error, "direct setup cleanup error", cleanup_errors)


def direct_child_arguments(
    command: list[str],
    event_descriptor: int,
    key_descriptor: int,
    acknowledgement_descriptor: int,
    wrapper_socket_path: Path,
    parent_target_socket_path: Path,
    wrapper_target_socket_path: Path,
) -> list[str]:
    return [
        sys.executable,
        str(Path(__file__).resolve()),
        DIRECT_CHILD_ARGUMENT,
        str(event_descriptor),
        str(key_descriptor),
        str(acknowledgement_descriptor),
        str(wrapper_socket_path),
        str(parent_target_socket_path),
        str(wrapper_target_socket_path),
        str(os.getpid()),
        "--",
        *command,
    ]


def start_direct_wrapper(
    resources: DirectSpawnResources,
    root: Path,
    arguments: list[str],
    inherited_descriptors: tuple[int, ...],
) -> tuple[subprocess.Popen[bytes], Path, Path]:
    stdout_path, stderr_path = root / "stdout.log", root / "stderr.log"
    with stdout_path.open("wb") as stdout, stderr_path.open("wb") as stderr:
        wrapper = subprocess.Popen(
            arguments,
            stdout=stdout,
            stderr=stderr,
            start_new_session=True,
            pass_fds=inherited_descriptors,
        )
    resources.process = wrapper
    return wrapper, stdout_path, stderr_path


def acquire_direct_peer_endpoints(
    resources: DirectSpawnResources, root: Path
) -> DirectPeerEndpoints:
    wrapper_path = root / "w.sock"
    parent_target_path = root / "tp.sock"
    wrapper_target_path = root / "tw.sock"
    return DirectPeerEndpoints(
        wrapper_path,
        parent_target_path,
        wrapper_target_path,
        acquire_direct_listener(resources, wrapper_path),
        acquire_direct_listener(resources, parent_target_path),
    )


def restore_direct_descriptor_ownership(
    descriptors: set[int],
    owned: tuple[int, ...],
    primary_error: BaseException,
) -> None:
    for descriptor in owned:
        try:
            descriptors.add(descriptor)
        except BaseException as cleanup_error:
            append_secondary_error(
                primary_error,
                "direct descriptor ownership restore failed",
                cleanup_error,
            )


def adopt_direct_channel(
    resources: DirectSpawnResources,
    event_descriptor: int,
    key: bytes,
    endpoints: DirectPeerEndpoints,
) -> DirectChannel:
    os.set_blocking(event_descriptor, False)
    source = resources.descriptors
    channel = DirectChannel(
        event_descriptor,
        key,
        target_exec_required=LIBPROC is not None,
        descriptor_owner=DirectDescriptorOwner(event_descriptor, source),
        wrapper_listener=endpoints.wrapper_listener,
        wrapper_listener_owner=DirectDescriptorOwner(
            endpoints.wrapper_listener, source
        ),
        target_listener=endpoints.target_listener,
        target_listener_owner=DirectDescriptorOwner(
            endpoints.target_listener, source
        ),
        wrapper_socket_path=endpoints.wrapper_path,
        target_socket_path=endpoints.parent_target_path,
        peer_identity_required=LIBPROC is not None,
    )
    owned = (
        event_descriptor,
        endpoints.wrapper_listener,
        endpoints.target_listener,
    )
    try:
        for descriptor in owned:
            resources.descriptors.remove(descriptor)
        return channel
    except BaseException as primary_error:
        try:
            interruption_safe_call(
                lambda: restore_direct_descriptor_ownership(
                    resources.descriptors, owned, primary_error
                )
            )
        except BaseException as cleanup_error:
            append_secondary_error(
                primary_error,
                "direct descriptor ownership restore wait failed",
                cleanup_error,
            )
        raise primary_error


def prepare_direct_job(
    resources: DirectSpawnResources, command: list[str]
) -> PendingDirectJob:
    resources.root = Path(tempfile.mkdtemp(prefix="pomodorough-xcode-lifecycle-"))
    root = resources.root
    event_read, event_write = acquire_direct_pipe(resources)
    key_read, key_write = acquire_direct_pipe(resources)
    acknowledgement_read, acknowledgement_write = acquire_direct_pipe(resources)
    endpoints = acquire_direct_peer_endpoints(resources, root)
    key = secrets.token_bytes(DIRECT_CHANNEL_KEY_BYTES)
    arguments = direct_child_arguments(
        command,
        event_write,
        key_read,
        acknowledgement_read,
        endpoints.wrapper_path,
        endpoints.parent_target_path,
        endpoints.wrapper_target_path,
    )
    process, stdout_path, stderr_path = start_direct_wrapper(
        resources,
        root,
        arguments,
        (event_write, key_read, acknowledgement_read),
    )
    for descriptor in (event_write, key_read, acknowledgement_read):
        close_direct_descriptor(resources.descriptors, descriptor)
    os.write(key_write, key)
    close_direct_descriptor(resources.descriptors, key_write)
    channel = adopt_direct_channel(resources, event_read, key, endpoints)
    return PendingDirectJob(
        root,
        stdout_path,
        stderr_path,
        process,
        channel,
        acknowledgement_write,
    )


def spawn_direct_job(
    command: list[str],
    deadline: float | None,
    cleanup_reserve: float = CLEANUP_RESERVE_SECONDS,
    wrapper_reap_seconds: float = DIRECT_WRAPPER_REAP_SECONDS,
    authenticated: Callable[[], None] | None = None,
) -> DirectJob:
    resources = DirectSpawnResources()
    channel: DirectChannel | None = None
    tracked_process: subprocess.Popen[bytes] | None = None
    try:
        pending = prepare_direct_job(resources, command)
        tracked_process = pending.process
        track_direct_child(tracked_process)
        channel = pending.channel
        marker = direct_job_marker(channel.key) if LIBPROC is not None else None
        identity = await_direct_identity(
            channel, pending.process, deadline, cleanup_reserve
        )
        if authenticated is not None:
            authenticated()
        if channel.peer_identity_required:
            write_direct_wrapper_acknowledgement(
                pending.acknowledgement_write, identity
            )
        elif os.write(pending.acknowledgement_write, b"1") != 1:
            raise SimulatorLifecycleError(
                "direct wrapper acknowledgement unavailable"
            )
        close_direct_descriptor(
            resources.descriptors, pending.acknowledgement_write
        )
        wrapper_reap_seconds = min(wrapper_reap_seconds, cleanup_reserve)
        return DirectJob(
            pending.root,
            pending.stdout_path,
            pending.stderr_path,
            pending.process,
            identity,
            channel,
            wrapper_reap_seconds,
            marker,
        )
    except BaseException as error:
        with TerminationDeferred():
            cleanup_failed_direct_spawn(
                error, resources, channel, tracked_process, deadline
            )
        raise


def cleanup_failed_direct_spawn(
    error: BaseException,
    resources: DirectSpawnResources,
    channel: DirectChannel | None,
    tracked_process: subprocess.Popen[bytes] | None,
    deadline: float | None,
) -> None:
    errors: list[str] = []
    if channel is not None:
        record_cleanup_failure(errors, "channel close failed", lambda: close_direct_channel(channel))
    errors.extend(cleanup_direct_spawn(resources, deadline))
    if tracked_process is not None:
        untrack_direct_child(tracked_process)
    append_direct_spawn_cleanup(error, errors)


def launchd_domain() -> str:
    if sys.platform != "darwin" or not Path(LAUNCHCTL).is_file():
        raise SimulatorLifecycleError("Darwin launchd containment is unavailable")
    return f"gui/{os.getuid()}"


def launchctl_deadlines(
    started_at: float,
    deadline: float | None,
    maximum: float,
    process_cleanup_deadline: float | None,
) -> tuple[float, float, float]:
    command_by = started_at + LAUNCHCTL_AUTHENTICATION_SECONDS + maximum
    if process_cleanup_deadline is None:
        cleanup_by = command_by + LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        if deadline is not None:
            cleanup_by = min(cleanup_by, deadline)
        command_by = min(
            command_by,
            cleanup_by - LAUNCHCTL_PROCESS_CLEANUP_SECONDS,
        )
    else:
        cleanup_by = process_cleanup_deadline
        if deadline is not None:
            command_by = min(command_by, deadline)
        command_by = min(
            command_by,
            cleanup_by - LAUNCHCTL_PROCESS_CLEANUP_SECONDS,
        )
    available = command_by - started_at
    command_seconds = min(maximum, available / 2)
    authentication = min(LAUNCHCTL_AUTHENTICATION_SECONDS, available - command_seconds)
    command_seconds = min(maximum, available - authentication)
    if authentication <= 0 or command_seconds <= 0:
        raise SimulatorLifecycleError("launchd containment deadline expired")
    return started_at + authentication, command_seconds, cleanup_by


def launchctl_result(
    command: list[str],
    authenticate_by: float,
    command_seconds: float,
    cleanup_cap: float,
) -> subprocess.CompletedProcess[str]:
    deadlines: tuple[float, float] | None = None

    def begin_command() -> None:
        nonlocal deadlines
        finish_by = time.monotonic() + command_seconds
        cleanup_by = finish_by + LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        if cleanup_by > cleanup_cap:
            raise SimulatorLifecycleError("launchd containment deadline expired")
        deadlines = finish_by, cleanup_by

    setup_reserve = command_seconds + LAUNCHCTL_PROCESS_CLEANUP_SECONDS
    job = spawn_direct_job(
        command,
        authenticate_by + setup_reserve,
        setup_reserve,
        LAUNCHCTL_WRAPPER_REAP_SECONDS,
        authenticated=begin_command,
    )
    if deadlines is None:
        raise SimulatorLifecycleError("direct wrapper authentication unavailable")
    finish_by, cleanup_by = deadlines
    cleanup_reserve = cleanup_by - finish_by
    timeout = max(0.0, finish_by - time.monotonic())
    completion = complete_direct_job(job, timeout, cleanup_by, cleanup_reserve)
    if completion.cleanup_error is not None:
        detail = f"launchctl process cleanup failed: {completion.cleanup_error}"
        if completion.returncode is None:
            cleanup_error = SimulatorLifecycleError(detail)
            raise SimulatorLifecycleError(
                f"launchctl timeout cleanup failed: {completion.cleanup_error}"
            ) from cleanup_error
        if completion.returncode == 0:
            raise SimulatorLifecycleError(detail)
        stderr = f"{completion.stderr}\n{detail}\n"
    else:
        stderr = completion.stderr
    if completion.returncode is None:
        raise subprocess.TimeoutExpired(command, timeout, completion.stdout, stderr)
    return subprocess.CompletedProcess(
        command, completion.returncode, completion.stdout, stderr
    )


def launchctl_run(
    arguments: list[str],
    deadline: float | None,
    maximum: float = 2.0,
    process_cleanup_deadline: float | None = None,
) -> subprocess.CompletedProcess[str]:
    command = [LAUNCHCTL, *arguments]
    started_at = time.monotonic()
    authenticate_by, command_seconds, cleanup_by = launchctl_deadlines(
        started_at, deadline, maximum, process_cleanup_deadline
    )
    try:
        return launchctl_result(command, authenticate_by, command_seconds, cleanup_by)
    except subprocess.TimeoutExpired as error:
        raise SimulatorLifecycleError("launchctl timed out") from error


def launchctl_retry(
    arguments: list[str],
    deadline: float,
    maximum: float = LAUNCHCTL_RETRY_SECONDS,
    process_cleanup_deadline: float | None = None,
) -> subprocess.CompletedProcess[str]:
    # Process cleanup ends by the deadline unless the caller lets it run later.
    cleanup_by = deadline
    if process_cleanup_deadline is not None:
        cleanup_by = process_cleanup_deadline
    command_deadline = min(deadline, cleanup_by - LAUNCHCTL_PROCESS_CLEANUP_SECONDS)
    last_timeout: SimulatorLifecycleError | None = None
    while True:
        command_budget = command_deadline - time.monotonic()
        if command_budget <= 0:
            break
        attempt_maximum = min(maximum, command_budget)
        try:
            return launchctl_run(
                arguments, command_deadline, attempt_maximum, cleanup_by
            )
        except SimulatorLifecycleError as error:
            if not isinstance(error.__cause__, subprocess.TimeoutExpired):
                raise
            last_timeout = error
    if last_timeout is not None:
        raise last_timeout
    raise SimulatorLifecycleError("launchd containment deadline expired")


def launchd_plist(
    job: LaunchdJob,
    command: list[str],
    combine_stderr: bool,
    acknowledgement_token: str,
) -> dict[str, object]:
    arguments = [
        sys.executable,
        str(Path(__file__).resolve()),
        CONTAINED_CHILD_ARGUMENT,
        str(job.status_path),
        str(job.identity_path),
        str(job.coalition_path),
        str(job.acknowledgement_path),
        acknowledgement_token,
        "1" if combine_stderr else "0",
        "--",
        *command,
    ]
    return {
        "Label": job.label,
        "ProgramArguments": arguments,
        "WorkingDirectory": os.getcwd(),
        "EnvironmentVariables": dict(os.environ),
        "RunAtLoad": True,
        "ProcessType": "Interactive",
        "ExitTimeOut": LAUNCHD_EXIT_TIMEOUT_SECONDS,
        "Umask": 0o077,
        "StandardOutPath": str(job.stdout_path),
        "StandardErrorPath": str(job.stderr_path),
    }


def create_launchd_job() -> LaunchdJob:
    # No new job once termination is requested, even one a broad handler
    # recorded as an error instead of letting it unwind.
    if TERMINATION.signal_number is not None:
        raise RunnerTerminated(TERMINATION.signal_number)
    label = f"com.pomodorough.xcode-tests.{secrets.token_hex(16)}"
    service = f"{launchd_domain()}/{label}"
    root_path = tempfile.mkdtemp(prefix="pomodorough-xcode-tests-")
    # The root exists from here on. A SIGTERM or Ctrl-C handled before the
    # caller's guarded block starts must not leave it behind, so the caller
    # starts that block right after this returns.
    try:
        root = Path(root_path)
        return LaunchdJob(
            label,
            service,
            root,
            root / "stdout.log",
            root / "stderr.log",
            root / "status.json",
            root / "identity.json",
            root / "coalition.json",
            root / "acknowledgement.json",
        )
    except BaseException as error:
        with TerminationDeferred():
            cleanup_errors: list[str] = []
            record_cleanup_failure(
                cleanup_errors,
                "setup root removal failed",
                lambda: remove_job_root(Path(root_path)),
            )
            append_cleanup_errors(error, "launchd setup cleanup error", cleanup_errors)
        raise


def await_containment_handshake(
    job: LaunchdJob, setup_deadline: float | None
) -> tuple[object, int, ProcessIdentity]:
    handshake_by = time.monotonic() + CONTAINMENT_HANDSHAKE_SECONDS
    # A launchctl call that times out here has already failed the handshake,
    # so its process cleanup may run past the handshake window, up to the
    # setup deadline. Reserving that cleanup inside the window left the
    # wrapper about 1 s to authenticate, which load exceeded (R54-APB10).
    cleanup_by = handshake_by + LAUNCHCTL_PROCESS_CLEANUP_SECONDS
    if setup_deadline is not None:
        handshake_by = min(handshake_by, setup_deadline)
        cleanup_by = min(cleanup_by, setup_deadline)
    payload = wait_for_containment_sidecar(job, handshake_by)
    coalition_id, wrapper_identity = launchd_service_containment(
        job, handshake_by, cleanup_by
    )
    return payload, coalition_id, wrapper_identity


def write_containment_acknowledgement(
    job: LaunchdJob,
    acknowledgement_token: str,
    coalition_id: int,
    deadline: float | None,
) -> None:
    payload = {"token": acknowledgement_token, "resource_coalition_id": coalition_id}
    try:
        if deadline is None:
            write_atomic_json(job.acknowledgement_path, payload)
        else:
            content = json.dumps(payload, sort_keys=True).encode("utf-8")
            write_bytes_bounded(
                job.acknowledgement_path,
                content,
                deadline,
                ATOMIC_WRITER_ARGUMENT,
                "containment acknowledgement",
            )
    except OSError as error:
        raise SimulatorLifecycleError(
            "containment acknowledgement write failed: "
            f"{safe_exception_text(error)}"
        ) from error


def containment_setup_cleanup_errors(
    job: LaunchdJob,
    bootstrap_attempted: bool,
    coalition_id: int | None,
    deadline: float | None,
    cleanup_reserve: float,
) -> list[str]:
    errors: list[str] = []
    if bootstrap_attempted:
        record_cleanup_failure(
            errors,
            "containment abort failed",
            lambda: abort_containment_handshake(
                job, coalition_id, deadline, cleanup_reserve
            ),
        )
    retire_job_root(errors, job, deadline, "setup root removal failed")
    return errors


def spawn_contained_job(
    command: list[str],
    combine_stderr: bool,
    deadline: float | None,
    bootstrap_maximum: float = 2.0,
    cleanup_reserve: float = CLEANUP_RESERVE_SECONDS,
) -> LaunchdJob:
    acknowledgement_token = secrets.token_hex(32)
    setup_deadline = reserved_deadline(deadline, cleanup_reserve)
    bootstrap_attempted = False
    coalition_id: int | None = None
    job = create_launchd_job()
    try:
        plist_path = job.root / "job.plist"
        with plist_path.open("wb") as stream:
            plistlib.dump(
                launchd_plist(job, command, combine_stderr, acknowledgement_token),
                stream,
            )
        bootstrap_attempted = True
        result = launchctl_run(
            ["bootstrap", launchd_domain(), str(plist_path)],
            setup_deadline,
            bootstrap_maximum,
        )
        if result.returncode:
            raise SimulatorLifecycleError(
                f"launchd bootstrap exited {result.returncode}: {result.stderr.strip()}"
            )
        containment_payload, coalition_id, wrapper_identity = await_containment_handshake(
            job, setup_deadline
        )
        bound_job = replace(job, coalition_id=coalition_id)
        validate_containment_sidecar(
            bound_job, wrapper_identity, containment_payload
        )
        write_containment_acknowledgement(
            job, acknowledgement_token, coalition_id, setup_deadline
        )
        if setup_deadline is not None and time.monotonic() >= setup_deadline:
            raise SimulatorLifecycleError("containment setup deadline expired")
        track_contained_job(bound_job)
        return bound_job
    except BaseException as error:
        with TerminationDeferred():
            cleanup_errors = containment_setup_cleanup_errors(
                job, bootstrap_attempted, coalition_id, deadline, cleanup_reserve
            )
            append_cleanup_errors(error, "launchd setup cleanup error", cleanup_errors)
        raise


def read_json(path: Path) -> object | None:
    if not path.exists():
        return None
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise SimulatorLifecycleError(f"invalid containment sidecar {path.name}") from error


def process_identity_from_payload(payload: object, label: str) -> ProcessIdentity:
    if not isinstance(payload, dict):
        raise SimulatorLifecycleError(f"invalid {label}")
    pid, started_at, token = (
        payload.get("pid"),
        payload.get("started_at"),
        payload.get("audit_token"),
    )
    valid_pid = isinstance(pid, int) and not isinstance(pid, bool) and pid > 0
    if not valid_pid or not isinstance(started_at, list) or len(started_at) != 2:
        raise SimulatorLifecycleError(f"invalid {label}")
    if (
        not all(isinstance(value, int) and not isinstance(value, bool) for value in started_at)
        or started_at[0] <= 0
        or started_at[1] < 0
    ):
        raise SimulatorLifecycleError(f"invalid {label} start time")
    if token is not None and (
        not isinstance(token, list)
        or len(token) != 8
        or not all(
            isinstance(value, int)
            and not isinstance(value, bool)
            and 0 <= value <= 0xFFFFFFFF
            for value in token
        )
    ):
        raise SimulatorLifecycleError(f"invalid {label} audit token")
    return ProcessIdentity(pid, tuple(started_at), None if token is None else tuple(token))


def direct_payload_keys(payload: dict[str, object], expected: set[str]) -> None:
    if set(payload) != expected:
        raise SimulatorLifecycleError("invalid direct channel payload")


def direct_payload_identity(
    payload: dict[str, object], event: str
) -> ProcessIdentity:
    direct_payload_keys(payload, {"event", "identity"})
    return process_identity_from_payload(payload["identity"], f"direct {event} identity")


def direct_identity_in(
    identity: ProcessIdentity, candidates: Iterable[ProcessIdentity]
) -> bool:
    return any(same_direct_process(identity, candidate) for candidate in candidates)


def take_direct_listener(
    channel: DirectChannel,
    owner_attribute: str,
    descriptor_attribute: str,
) -> DirectDescriptorOwner:
    owner = getattr(channel, owner_attribute)
    descriptor = getattr(channel, descriptor_attribute)
    if owner is None or owner.fileno() != descriptor or descriptor < 0:
        raise SimulatorLifecycleError("direct listener ownership unavailable")
    setattr(channel, descriptor_attribute, -1)
    setattr(channel, owner_attribute, None)
    return owner


def apply_direct_target_payload(
    channel: DirectChannel, payload: dict[str, object], event: str,
    deadline: float | None,
) -> None:
    identity = direct_payload_identity(payload, event)
    if event == "target":
        if channel.wrapper is None or channel.target is not None or channel.failure:
            raise SimulatorLifecycleError("duplicate direct target identity")
        if same_direct_process(identity, channel.wrapper):
            raise SimulatorLifecycleError("invalid direct target identity")
        target_version = direct_audit_pid_version(identity)
        if identity.audit_token is not None and target_version is None:
            raise SimulatorLifecycleError("invalid direct target identity")
        if channel.target_exec_required and target_version is None:
            raise SimulatorLifecycleError("invalid direct target identity")
        if channel.peer_identity_required:
            listener = take_direct_listener(
                channel, "target_listener_owner", "target_listener"
            )
            channel.target_pending_peer = owned_direct_peer(
                bind_direct_peer_identity(
                    listener,
                    channel.target_socket_path,
                    identity,
                    deadline,
                )
            )
            channel.target_peer = channel.target_pending_peer
            channel.target_pending_peer = -1
            if os.write(direct_descriptor(channel.target_peer), b"1") != 1:
                raise SimulatorLifecycleError("direct target acknowledgement unavailable")
        channel.target_exec_required = target_version is not None
    else:
        previous = channel.target
        if previous is None or channel.failure or channel.returncode is not None:
            raise SimulatorLifecycleError("out-of-order direct target exec identity")
        validate_direct_target_transition(previous, identity)
        if channel.peer_identity_required:
            current = await_peer_identity_covering_exec_report(
                direct_descriptor(channel.target_peer),
                identity,
                direct_message_deadline(deadline),
            )
            if current is None:
                raise SimulatorLifecycleError("forged direct target exec identity")
        channel.target_exec_observed = True
        channel.target_identities.add(previous)
    channel.target = identity
    channel.target_identities.add(identity)


def apply_direct_payload(
    channel: DirectChannel, payload: dict[str, object], deadline: float | None = None
) -> None:
    event = payload.get("event")
    if event == "wrapper":
        if channel.peer_identity_required:
            direct_payload_keys(payload, {"event"})
            if channel.sequence != 0 or channel.wrapper_ready:
                raise SimulatorLifecycleError("duplicate direct wrapper identity")
            channel.wrapper_ready = True
            return
        identity = direct_payload_identity(payload, event)
        if channel.sequence != 0 or channel.wrapper is not None:
            raise SimulatorLifecycleError("duplicate direct wrapper identity")
        channel.wrapper = identity
    elif event in ("target", "target-exec"):
        apply_direct_target_payload(channel, payload, event, deadline)
    elif event == "descendant":
        if channel.target is None or channel.failure:
            raise SimulatorLifecycleError("out-of-order direct descendant identity")
        identity = direct_payload_identity(payload, event)
        if channel.wrapper is not None and same_direct_process(identity, channel.wrapper):
            raise SimulatorLifecycleError("invalid direct descendant identity")
        if same_direct_process(identity, channel.target):
            return
        if not direct_identity_in(identity, channel.descendants):
            channel.descendants.add(identity)
    elif event == "status":
        direct_payload_keys(payload, {"event", "returncode"})
        if channel.target is None or channel.returncode is not None or channel.failure:
            raise SimulatorLifecycleError("duplicate direct command status")
        if channel.target_exec_required and not channel.target_exec_observed:
            raise SimulatorLifecycleError("direct command status precedes target exec identity")
        returncode = payload["returncode"]
        if isinstance(returncode, bool) or not isinstance(returncode, int):
            raise SimulatorLifecycleError("invalid direct command return code")
        channel.returncode = returncode
    elif event == "error":
        direct_payload_keys(payload, {"event", "message"})
        if channel.failure is not None or channel.returncode is not None:
            raise SimulatorLifecycleError("duplicate direct command error")
        if not isinstance(payload["message"], str):
            raise SimulatorLifecycleError("invalid direct command error")
        channel.failure = payload["message"]
    else:
        raise SimulatorLifecycleError("invalid direct channel event")


def apply_direct_message(
    channel: DirectChannel, content: bytes, deadline: float | None = None
) -> None:
    try:
        message = json.loads(content)
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise SimulatorLifecycleError("invalid direct channel message") from error
    if not isinstance(message, dict) or set(message) != {"mac", "payload", "sequence"}:
        raise SimulatorLifecycleError("invalid direct channel message")
    sequence, payload, received = message["sequence"], message["payload"], message["mac"]
    if isinstance(sequence, bool) or sequence != channel.sequence + 1:
        raise SimulatorLifecycleError("invalid direct channel sequence")
    if not isinstance(payload, dict) or not isinstance(received, str):
        raise SimulatorLifecycleError("invalid direct channel message")
    expected = hmac.new(
        channel.key, direct_message_bytes(sequence, payload), hashlib.sha256
    ).hexdigest()
    if not hmac.compare_digest(received, expected):
        raise SimulatorLifecycleError("unauthenticated direct channel message")
    apply_direct_payload(channel, payload, deadline)
    channel.sequence = sequence


def close_direct_channel_owner_group(
    owners: tuple[DirectPeer, ...],
    primary_error: BaseException | None = None,
    label: str = "additional descriptor close failed",
) -> None:
    first_error = primary_error
    seen_descriptors: set[int] = set()
    seen_objects: set[int] = set()
    pending: list[DirectPeer] = []
    for owner in owners:
        if not isinstance(owner, int):
            identity = id(owner)
            if identity in seen_objects:
                continue
            seen_objects.add(identity)
        try:
            descriptor = direct_descriptor(owner)
        except BaseException as error:
            descriptor = None
            first_error = record_direct_close_error(first_error, error, label)
        if descriptor is not None:
            if descriptor < 0:
                continue
            if descriptor in seen_descriptors:
                disarm_direct_peer_alias(owner, descriptor)
                continue
            seen_descriptors.add(descriptor)
        pending.append(owner)
    for owner in pending:
        try:
            close_direct_peer_owner(owner, None, "direct descriptor close failed")
        except BaseException as error:
            first_error = record_direct_close_error(first_error, error, label)
    if primary_error is None and first_error is not None:
        raise first_error


def disarm_direct_peer_alias(owner: DirectPeer, descriptor: int) -> None:
    if isinstance(owner, DirectDescriptorOwner):
        owner.disarm_alias(descriptor)
        return
    if not isinstance(owner, DIRECT_SOCKET_TYPE):
        return
    detached = DIRECT_SOCKET_TYPE.detach(owner)
    if detached == descriptor:
        return
    if detached >= 0:
        os.close(detached)
    raise OSError("duplicate direct socket descriptor changed")


def close_direct_channel_owners(owners: tuple[DirectPeer, ...]) -> None:
    interruption_safe_call(lambda: close_direct_channel_owner_group(owners))


def record_direct_close_error(
    first_error: BaseException | None,
    error: BaseException,
    label: str = "additional descriptor close failed",
) -> BaseException:
    if first_error is None:
        return error
    append_secondary_error(first_error, label, error)
    return first_error


def close_direct_channel_state(channel: DirectChannel) -> None:
    owners: tuple[DirectPeer, ...] = (
        channel.descriptor_owner or channel.descriptor,
        channel.wrapper_listener_owner or channel.wrapper_listener,
        channel.wrapper_pending_peer,
        channel.wrapper_peer,
        channel.target_listener_owner or channel.target_listener,
        channel.target_pending_peer,
        channel.target_peer,
    )
    channel.descriptor = -1
    channel.descriptor_owner = None
    channel.wrapper_listener_owner = None
    channel.wrapper_listener = -1
    channel.wrapper_pending_peer = -1
    channel.wrapper_peer = -1
    channel.target_listener_owner = None
    channel.target_listener = -1
    channel.target_pending_peer = -1
    channel.target_peer = -1
    channel.closed = True
    close_direct_channel_owner_group(owners)


def close_direct_channel(channel: DirectChannel) -> None:
    interruption_safe_call(lambda: close_direct_channel_state(channel))


def pump_direct_channel(channel: DirectChannel, deadline: float | None) -> None:
    if channel.descriptor < 0:
        return
    work = 0
    try:
        while not channel.closed and work < DIRECT_CHANNEL_WORK_PER_PUMP:
            if deadline is not None and time.monotonic() >= deadline:
                return
            while b"\n" in channel.buffer and work < DIRECT_CHANNEL_WORK_PER_PUMP:
                if deadline is not None and time.monotonic() >= deadline:
                    return
                content, channel.buffer = channel.buffer.split(b"\n", 1)
                if len(content) > DIRECT_CHANNEL_LIMIT_BYTES:
                    raise SimulatorLifecycleError("direct channel frame exceeds limit")
                apply_direct_message(channel, content, deadline)
                work += 1
            if work >= DIRECT_CHANNEL_WORK_PER_PUMP:
                return
            chunk = os.read(channel.descriptor, DIRECT_CHANNEL_LIMIT_BYTES)
            work += 1
            if not chunk:
                close_direct_channel(channel)
                break
            channel.buffer += chunk
            if len(channel.buffer) > DIRECT_CHANNEL_LIMIT_BYTES and b"\n" not in channel.buffer:
                raise SimulatorLifecycleError("direct channel frame exceeds limit")
    except BlockingIOError:
        return
    except BaseException as error:
        cleanup_errors: list[str] = []
        record_cleanup_failure(
            cleanup_errors, "descriptor close failed", lambda: close_direct_channel(channel)
        )
        append_cleanup_errors(error, "direct channel cleanup error", cleanup_errors)
        raise
    if channel.closed and channel.buffer:
        raise SimulatorLifecycleError("truncated direct channel message")


def bounded_process_identity(
    pid: int, deadline: float, label: str = "direct process identity"
) -> ProcessIdentity | None:
    return deadline_call(
        lambda: direct_process_identity(pid), deadline, f"{label} deadline expired"
    )


def bounded_peer_process_identity(
    descriptor: int,
    pid: int,
    deadline: float | None,
    label: str = "direct process identity",
) -> ProcessIdentity | None:
    return deadline_call(
        lambda: stable_darwin_peer_identity(descriptor, pid),
        deadline,
        f"{label} deadline expired",
    )


def direct_peer_closed(peer_owner: DirectPeer) -> bool:
    descriptor = direct_descriptor(peer_owner)
    if descriptor < 0:
        return False
    try:
        peer = duplicate_direct_socket(descriptor)
    except OSError:
        return False
    primary_error: BaseException | None = None
    try:
        try:
            content = peer.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT)
        except (BlockingIOError, InterruptedError, OSError):
            return False
        return content == b""
    except BaseException as error:
        primary_error = error
        raise
    finally:
        complete_owned_cleanup(
            [("direct peer close failed", peer.close)], primary_error
        )


def await_peer_identity_matching_wrapper(
    descriptor: int, reported: ProcessIdentity, deadline: float
) -> ProcessIdentity | None:
    retry_deadline = deadline - DESCENDANT_POLL_SECONDS

    def inspect() -> ProcessIdentity | None:
        while time.monotonic() < retry_deadline:
            current = stable_darwin_peer_identity(descriptor, reported.pid)
            if current is not None:
                return current if same_direct_process(current, reported) else None
            if direct_peer_closed(descriptor):
                return None
            time.sleep(bounded_wait(retry_deadline, DESCENDANT_POLL_SECONDS))
        return None

    return deadline_call(
        inspect, deadline, "direct process identity deadline expired"
    )


def await_peer_identity_covering_exec_report(
    descriptor: int, reported: ProcessIdentity, deadline: float
) -> ProcessIdentity | None:
    # Synchronous first sample: conclusive forgery must report forged even
    # when a loaded runner already exhausted the caller's deadline.
    try:
        first = stable_darwin_peer_identity(descriptor, reported.pid)
    except (OSError, SimulatorLifecycleError):
        first = None
    if first is not None:
        if peer_identity_covers_exec_report(reported, first):
            return first
        if not peer_identity_precedes_exec_report(reported, first):
            return None
    elif direct_peer_closed(descriptor):
        return reported
    # Clamp an already-exhausted budget to one poll interval so an
    # inconclusive sample still yields a forged verdict instead of racing
    # the outer timeout; rejection is fail-closed either way.
    effective = max(deadline, time.monotonic() + DESCENDANT_POLL_SECONDS)
    # Reserve completion margin so the inner poll returns forged before the
    # outer deadline_call can time out with deadline-expired under load.
    retry_deadline = effective - max(
        DESCENDANT_POLL_SECONDS, PEER_IDENTITY_COMPLETION_RESERVE_SECONDS
    )

    def inspect() -> ProcessIdentity | None:
        while time.monotonic() < retry_deadline:
            current = stable_darwin_peer_identity(descriptor, reported.pid)
            if current is not None:
                if peer_identity_covers_exec_report(reported, current):
                    return current
                if not peer_identity_precedes_exec_report(reported, current):
                    return None
            elif direct_peer_closed(descriptor):
                return reported
            time.sleep(bounded_wait(retry_deadline, DESCENDANT_POLL_SECONDS))
        return None

    return deadline_call(
        inspect, effective, "direct target identity deadline expired"
    )


def await_direct_wrapper_peer_identity(
    descriptor: int, pid: int, deadline: float
) -> ProcessIdentity | None:
    if time.monotonic() >= deadline:
        raise OperationDeadlineExpired("direct wrapper identity deadline expired")
    retry_deadline = peer_identity_poll_deadline(deadline)
    while time.monotonic() < retry_deadline:
        try:
            current = deadline_call(
                lambda: stable_darwin_peer_identity(descriptor, pid),
                retry_deadline,
                "direct wrapper identity sample deadline expired",
            )
        except OperationDeadlineExpired:
            return None
        if current is not None:
            return current if direct_audit_pid_version(current) is not None else None
        if direct_peer_closed(descriptor):
            return None
        time.sleep(bounded_wait(retry_deadline, DESCENDANT_POLL_SECONDS))
    return None


def direct_message_deadline(deadline: float | None) -> float:
    handshake_by = time.monotonic() + DIRECT_IDENTITY_READ_SECONDS
    return min(handshake_by, deadline) if deadline is not None else handshake_by


def close_direct_bind_owners(
    listener: DirectDescriptorOwner | int,
    peer: DirectPeer,
    transferred: bool,
    primary_error: BaseException | None,
    peer_label: str,
) -> None:
    operations: list[tuple[str, Callable[[], object]]] = []
    if not transferred and not (isinstance(peer, int) and peer < 0):
        operations.append(
            (peer_label, lambda: close_direct_peer_owner(peer, None, peer_label))
        )
    if isinstance(listener, DirectDescriptorOwner):
        operations.append(("direct listener close failed", listener.close))
    complete_owned_cleanup(operations, primary_error)


def close_bound_direct_listener(
    listener: DirectDescriptorOwner | int, descriptor: int
) -> None:
    if isinstance(listener, DirectDescriptorOwner):
        listener.close()
    else:
        os.close(descriptor)


def bind_direct_peer_identity(
    listener_owner: DirectDescriptorOwner | int,
    socket_path: Path | None,
    identity: ProcessIdentity,
    deadline: float | None,
) -> DirectPeer:
    peer: DirectPeer = -1
    transferred = False
    primary_error: BaseException | None = None
    try:
        listener_descriptor = direct_descriptor(listener_owner)
        if listener_descriptor < 0 or socket_path is None:
            raise SimulatorLifecycleError("direct peer identity unavailable")
        peer_deadline = direct_message_deadline(deadline)
        peer = owned_direct_peer(accept_direct_peer(listener_descriptor, peer_deadline))
        current = await_peer_identity_matching_wrapper(
            direct_descriptor(peer), identity, peer_deadline
        )
        if current is None or not same_direct_process(current, identity):
            raise SimulatorLifecycleError("forged direct peer identity")
        close_bound_direct_listener(listener_owner, listener_descriptor)
        transferred = True
        return peer
    except BaseException as error:
        primary_error = error
        raise
    finally:
        close_direct_bind_owners(
            listener_owner,
            peer,
            transferred,
            primary_error,
            "direct peer cleanup error: peer close failed",
        )


def bind_direct_wrapper_peer(
    listener_owner: DirectDescriptorOwner | int,
    socket_path: Path | None,
    pid: int,
    deadline: float,
) -> tuple[DirectPeer, ProcessIdentity]:
    peer: DirectPeer = -1
    transferred = False
    primary_error: BaseException | None = None
    try:
        listener_descriptor = direct_descriptor(listener_owner)
        if listener_descriptor < 0 or socket_path is None:
            raise SimulatorLifecycleError("direct wrapper listener unavailable")
        peer = owned_direct_peer(accept_direct_peer(listener_descriptor, deadline))
        identity = await_direct_wrapper_peer_identity(
            direct_descriptor(peer), pid, deadline
        )
        if identity is None or identity.pid != pid:
            raise SimulatorLifecycleError("forged direct wrapper identity")
        close_bound_direct_listener(listener_owner, listener_descriptor)
        transferred = True
        return peer, identity
    except BaseException as error:
        primary_error = error
        raise
    finally:
        close_direct_bind_owners(
            listener_owner,
            peer,
            transferred,
            primary_error,
            "direct wrapper peer cleanup error: peer close failed",
        )


def bounded_direct_child_identity(
    parent: ProcessIdentity, pid: int, deadline: float
) -> ProcessIdentity | None:
    return deadline_call(
        lambda: direct_child_identity(parent, pid),
        deadline,
        "direct child identity deadline expired",
    )


def bounded_direct_children(
    parent: ProcessIdentity, deadline: float
) -> set[ProcessIdentity]:
    current = bounded_process_identity(parent.pid, deadline)
    if current is None or not same_direct_process(current, parent):
        return set()
    process_ids = deadline_call(
        lambda: direct_child_process_ids(parent.pid),
        deadline,
        "direct child census deadline expired",
    )
    current = bounded_process_identity(parent.pid, deadline)
    if current is None or not same_direct_process(current, parent):
        return set()
    children = {
        identity
        for pid in process_ids
        if (identity := bounded_direct_child_identity(parent, pid, deadline)) is not None
    }
    current = bounded_process_identity(parent.pid, deadline)
    return children if current is not None and same_direct_process(current, parent) else set()


def await_direct_identity(
    channel: DirectChannel,
    process: subprocess.Popen[bytes],
    deadline: float | None,
    cleanup_reserve: float = CLEANUP_RESERVE_SECONDS,
) -> ProcessIdentity:
    started = time.monotonic()
    handshake_by = started + DIRECT_WRAPPER_HANDSHAKE_SECONDS
    setup_deadline = reserved_deadline(deadline, cleanup_reserve)
    if setup_deadline is not None:
        handshake_by = min(handshake_by, setup_deadline)
    while time.monotonic() < handshake_by:
        pump_direct_channel(channel, handshake_by)
        if channel.failure is not None:
            raise SimulatorLifecycleError(f"direct wrapper failed: {channel.failure}")
        if channel.peer_identity_required and channel.wrapper_ready:
            listener = take_direct_listener(
                channel, "wrapper_listener_owner", "wrapper_listener"
            )
            peer, identity = bind_direct_wrapper_peer(
                listener,
                channel.wrapper_socket_path,
                process.pid,
                direct_handshake_progress_deadline(setup_deadline),
            )
            channel.wrapper_pending_peer = owned_direct_peer(peer)
            channel.wrapper_peer = channel.wrapper_pending_peer
            channel.wrapper_pending_peer = -1
            channel.wrapper = identity
            return identity
        identity = channel.wrapper
        if identity is not None:
            current = bounded_process_identity(
                process.pid, direct_handshake_progress_deadline(setup_deadline)
            )
            if (
                identity.pid != process.pid
                or current is None
                or not same_direct_process(current, identity)
            ):
                raise SimulatorLifecycleError("forged direct wrapper identity")
            channel.wrapper = current
            return current
        if channel.closed or process.poll() is not None:
            raise SimulatorLifecycleError("direct wrapper exited before identity handshake")
        time.sleep(bounded_wait(handshake_by, DESCENDANT_POLL_SECONDS))
    raise direct_handshake_timeout(channel, process, started)


def direct_handshake_timeout(
    channel: DirectChannel, process: subprocess.Popen[bytes], started: float
) -> DirectHandshakeTimeout:
    elapsed = time.monotonic() - started
    # Read CPU time before poll(), which reaps an exited wrapper.
    cpu = darwin_process_cpu_seconds(process.pid)
    returncode = process.poll()
    state = "alive" if returncode is None else f"exited {returncode}"
    cpu_text = "unavailable" if cpu is None else f"{cpu:.3f}s"
    return DirectHandshakeTimeout(
        f"elapsed={elapsed:.3f}s wrapper_pid={process.pid} wrapper={state} "
        f"wrapper_cpu={cpu_text} events={channel.sequence} "
        f"buffered_bytes={len(channel.buffer)} "
        f"channel={'closed' if channel.closed else 'open'}"
    )


def darwin_direct_ancestry_maps(
    deadline: float, timeout_message: str
) -> tuple[
    dict[int, list[DarwinDirectAncestry]],
    dict[int, list[DarwinDirectAncestry]],
    dict[tuple[int, tuple[int, int]], int],
]:
    children_by_parent: dict[int, list[DarwinDirectAncestry]] = {}
    children_by_original_parent: dict[int, list[DarwinDirectAncestry]] = {}
    unique_ids: dict[tuple[int, tuple[int, int]], int] = {}
    for pid in all_process_ids(deadline, timeout_message):
        require_census_budget(deadline, timeout_message)
        record = stable_darwin_direct_ancestry(pid)
        require_census_budget(deadline, timeout_message)
        if record is not None:
            unique_ids[direct_identity_key(record.identity)] = record.unique_id
            children_by_parent.setdefault(record.parent_unique_id, []).append(record)
            if record.original_parent_version > 0:
                children_by_original_parent.setdefault(
                    record.original_parent_version, []
                ).append(record)
    return children_by_parent, children_by_original_parent, unique_ids


def collect_darwin_direct_descendants(
    ancestors: set[ProcessIdentity], deadline: float
) -> set[ProcessIdentity]:
    timeout_message = "direct Darwin process census deadline expired"
    by_parent, by_original_parent, unique_ids = darwin_direct_ancestry_maps(
        deadline, timeout_message
    )
    known = {direct_identity_key(identity) for identity in ancestors}
    pending = [
        (identity, unique_ids.get(direct_identity_key(identity)))
        for identity in ancestors
    ]
    descendants: set[ProcessIdentity] = set()
    while pending:
        require_census_budget(deadline, timeout_message)
        parent, parent_unique_id = pending.pop()
        candidates = list(by_parent.get(parent_unique_id, []))
        parent_version = direct_audit_pid_version(parent)
        if parent_version is not None:
            candidates.extend(by_original_parent.get(parent_version, []))
        for record in candidates:
            require_census_budget(deadline, timeout_message)
            key = direct_identity_key(record.identity)
            if key in known:
                continue
            known.add(key)
            descendants.add(record.identity)
            pending.append((record.identity, record.unique_id))
    return descendants


def inspect_darwin_direct_descendants(
    ancestors: set[ProcessIdentity], deadline: float
) -> set[ProcessIdentity]:
    return deadline_call(
        lambda: collect_darwin_direct_descendants(ancestors, deadline),
        deadline,
        "direct Darwin process census deadline expired",
    )


def direct_descendant_census(
    job: DirectJob, deadline: float
) -> set[ProcessIdentity]:
    observed = set(job.channel.descendants)
    roots = observed | {job.identity} | set(job.channel.target_identities)
    if job.channel.target is not None:
        roots.add(job.channel.target)
    pending = list(roots)
    while pending:
        for identity in bounded_direct_children(pending.pop(), deadline) - roots:
            roots.add(identity)
            observed.add(identity)
            pending.append(identity)
    if LIBPROC is not None:
        if job.marker is not None:
            inspect_marked_darwin_processes(
                job.marker, deadline, job.channel.descendants
            )
            observed.update(job.channel.descendants)
            roots.update(observed)
        observed |= inspect_darwin_direct_descendants(roots, deadline)
    excluded = {direct_identity_key(job.identity)}
    if job.channel.target is not None:
        excluded.add(direct_identity_key(job.channel.target))
    descendants = {
        direct_identity_key(identity): identity
        for identity in observed
        if direct_identity_key(identity) not in excluded
    }
    return set(descendants.values())


def direct_descendants(job: DirectJob, deadline: float) -> set[ProcessIdentity]:
    pump_direct_channel(job.channel, deadline)
    return direct_descendant_census(job, deadline)


def current_direct_identity(
    identity: ProcessIdentity, deadline: float, peer_descriptor: int = -1
) -> ProcessIdentity | None:
    current = (
        bounded_peer_process_identity(peer_descriptor, identity.pid, deadline)
        if LIBPROC is not None and peer_descriptor >= 0
        else bounded_process_identity(identity.pid, deadline)
    )
    if current is None or not same_direct_process(current, identity):
        return None
    return current


def live_direct_descendants(job: DirectJob, deadline: float) -> set[ProcessIdentity]:
    pump_direct_channel(job.channel, deadline)
    return {
        current
        for identity in direct_descendant_census(job, deadline)
        if (current := current_direct_identity(identity, deadline)) is not None
    }


def direct_job_status(job: DirectJob, deadline: float | None = None) -> int | None:
    pump_direct_channel(job.channel, deadline)
    if job.channel.failure is not None:
        raise SimulatorLifecycleError(
            f"direct command failed to start: {job.channel.failure}"
        )
    if job.channel.closed and job.channel.returncode is None:
        raise SimulatorLifecycleError("direct command channel closed before status")
    return job.channel.returncode


def launchd_service_pid(
    job: LaunchdJob, deadline: float, process_cleanup_deadline: float
) -> int:
    while time.monotonic() < deadline:
        result = launchctl_retry(
            ["print", job.service],
            deadline,
            process_cleanup_deadline=process_cleanup_deadline,
        )
        if service_is_absent(result):
            raise SimulatorLifecycleError("launchd containment disappeared")
        if result.returncode:
            raise SimulatorLifecycleError(
                f"launchd containment inspection exited {result.returncode}"
            )
        matches = re.findall(r"^\s*pid = ([1-9][0-9]*)\s*$", result.stdout, re.MULTILINE)
        if len(matches) == 1:
            return int(matches[0])
        if len(matches) > 1:
            raise SimulatorLifecycleError("ambiguous launchd containment process")
        wait = bounded_wait(deadline, DESCENDANT_POLL_SECONDS)
        if wait > 0:
            time.sleep(wait)
    raise SimulatorLifecycleError("launchd containment process unavailable")


def launchd_service_containment(
    job: LaunchdJob, deadline: float, process_cleanup_deadline: float
) -> tuple[int, ProcessIdentity]:
    pid = launchd_service_pid(job, deadline, process_cleanup_deadline)
    inspection = deadline_call(
        lambda: inspect_launchd_service_containment(pid),
        deadline,
        "launchd containment validation deadline expired",
    )
    if inspection is None:
        raise SimulatorLifecycleError("unstable launchd containment identity")
    identity, coalition_id, parent_coalition = inspection
    if coalition_id is None or coalition_id <= 0 or coalition_id == parent_coalition:
        raise SimulatorLifecycleError("unsafe contained coalition identity")
    return coalition_id, identity


def inspect_launchd_service_containment(
    pid: int,
) -> tuple[ProcessIdentity, int | None, int | None] | None:
    first_identity = process_identity(pid)
    first_coalition = resource_coalition_id(pid)
    parent_coalition = resource_coalition_id(os.getpid())
    second_coalition = resource_coalition_id(pid)
    second_identity = process_identity(pid)
    if (
        first_identity is None
        or first_identity != second_identity
        or first_coalition != second_coalition
    ):
        return None
    return first_identity, first_coalition, parent_coalition


def wait_for_containment_sidecar(job: LaunchdJob, deadline: float) -> object:
    while time.monotonic() < deadline:
        payload = read_json(job.coalition_path)
        if payload is not None:
            return payload
        status = read_json(job.status_path)
        if status is not None:
            raise SimulatorLifecycleError("contained wrapper exited before acknowledgement")
        time.sleep(min(DESCENDANT_POLL_SECONDS, deadline - time.monotonic()))
    raise SimulatorLifecycleError("contained coalition identity unavailable")


def validate_containment_sidecar(
    job: LaunchdJob, wrapper_identity: ProcessIdentity, payload: object
) -> None:
    if not isinstance(payload, dict):
        raise SimulatorLifecycleError("invalid contained coalition identity")
    coalition_id = payload.get("resource_coalition_id")
    sidecar_identity = process_identity_from_payload(
        payload.get("wrapper"), "contained wrapper identity"
    )
    if coalition_id != job.coalition_id or sidecar_identity != wrapper_identity:
        raise SimulatorLifecycleError("forged contained coalition identity")


def job_status(job: LaunchdJob, deadline: float | None = None) -> int | None:
    payload = deadline_call(
        lambda: read_json(job.status_path),
        deadline,
        "contained command status read deadline expired",
    )
    if payload is None:
        return None
    if not isinstance(payload, dict) or "error" in payload:
        detail = payload.get("error") if isinstance(payload, dict) else payload
        raise SimulatorLifecycleError(f"contained command failed to start: {detail}")
    returncode = payload.get("returncode")
    if isinstance(returncode, bool) or not isinstance(returncode, int):
        raise SimulatorLifecycleError("invalid contained command return code")
    return returncode


def job_identity(job: LaunchdJob) -> ProcessIdentity | None:
    payload = read_json(job.identity_path)
    if payload is None:
        return None
    return process_identity_from_payload(payload, "contained command identity")


def job_coalition_id(job: LaunchdJob) -> int:
    coalition_id = job.coalition_id
    if coalition_id is None:
        raise SimulatorLifecycleError("contained coalition identity unavailable")
    if coalition_id <= 0:
        raise SimulatorLifecycleError("unsafe contained coalition identity")
    return coalition_id


def signal_job_root(job: LaunchdJob, requested: signal.Signals) -> bool:
    identity = job_identity(job)
    return identity is not None and signal_identity(identity, requested)


def service_is_absent(result: subprocess.CompletedProcess[str]) -> bool:
    diagnostic_patterns = {
        3: r"No such process\n?",
        113: (
            r'(?:Could not find service|Bad request\.\nCould not find service "[^"\r\n]+" '
            r"in domain for user gui: [0-9]+)\n?"
        ),
    }
    pattern = diagnostic_patterns.get(result.returncode)
    return (
        result.stdout == ""
        and pattern is not None
        and re.fullmatch(pattern, result.stderr) is not None
    )


def bootout_result_is_absent(result: subprocess.CompletedProcess[str]) -> bool:
    return service_is_absent(result) or (
        result.returncode == 3
        and result.stdout == ""
        and re.fullmatch(
            r"Boot-out failed: 3: No such process\n?", result.stderr
        )
        is not None
    )


def launchd_job_domain(job: LaunchdJob) -> str:
    domain, separator, label = job.service.rpartition("/")
    if not separator or not domain or label != job.label:
        raise SimulatorLifecycleError("invalid launchd containment service")
    return domain


def launchd_job_evidence(job: LaunchdJob, deadline: float | None) -> str:
    try:
        result = launchctl_run(["print", job.service], deadline)
    except SimulatorLifecycleError as error:
        return (
            f"service={job.service}\nlaunchd evidence error = "
            f"{safe_exception_text(error)}\n"
        )
    if service_is_absent(result):
        return f"service={job.service}\nstate=absent\n"
    if result.returncode:
        return f"service={job.service}\nlaunchctl-exit={result.returncode}\n"
    safe = re.compile(
        r"^(\s*(state|pid|active count|last exit code|last terminating signal|"
        r"resource coalition|jetsam coalition|ID|type|name|runs)\s*=|\s*[{}])"
    )
    lines = [line for line in result.stdout.splitlines() if safe.search(line)]
    try:
        coalition_id = job_coalition_id(job)
        census_deadline = deadline or time.monotonic() + CLEANUP_RESERVE_SECONDS
        lines.append(f"kernel coalition = {coalition_id}")
        lines.append(f"kernel member count = {len(coalition_members(coalition_id, census_deadline))}")
    except SimulatorLifecycleError as error:
        lines.append(
            f"kernel coalition evidence error = {safe_exception_text(error)}"
        )
    return f"service={job.service}\n" + "\n".join(lines) + "\n"


def pause_before_cleanup(deadline: float | None, maximum: float) -> None:
    wait = bounded_wait(deadline, maximum)
    if wait > 0:
        time.sleep(wait)


def bootout_job(
    job: LaunchdJob,
    deadline: float | None,
    process_cleanup_deadline: float | None = None,
) -> str | None:
    result = launchctl_run(
        ["bootout", launchd_job_domain(job), str(job.root / "job.plist")],
        deadline,
        LAUNCHCTL_BOOTOUT_SECONDS,
        process_cleanup_deadline,
    )
    if not result.returncode:
        return None
    if not bootout_result_is_absent(result):
        raise SimulatorLifecycleError(
            f"launchd bootout exited {result.returncode}: {result.stderr.strip()}"
        )
    return None


def bootout_job_label(job: LaunchdJob, deadline: float | None) -> None:
    launchd_job_domain(job)
    retry_by = cleanup_deadline(deadline, CONTAINMENT_LABEL_BOOTOUT_SECONDS)
    result = launchctl_retry(
        ["bootout", job.service], retry_by, LAUNCHCTL_BOOTOUT_SECONDS
    )
    if result.returncode and not bootout_result_is_absent(result):
        raise SimulatorLifecycleError(
            f"launchd label bootout exited {result.returncode}: "
            f"{result.stderr.strip()}"
        )


def retain_job_root(errors: list[str], job: LaunchdJob) -> None:
    detail = f"launchd job retained: label={job.label} root={job.root}"
    errors.append(detail)
    try:
        print(f"classification=containment-cleanup-failure; {detail}", file=sys.stderr)
    except BaseException:
        # The detail is already in errors; a closed stderr must not stop cleanup.
        pass


def retire_job_root(
    errors: list[str], job: LaunchdJob, deadline: float | None, removal_label: str
) -> None:
    # The root holds job.plist, the only durable record of a label that may
    # still be loaded. After any cleanup error, boot the label out or confirm
    # it absent before removing the root; otherwise keep the root and name
    # both on stderr, so the registration can still be found and removed.
    if errors:
        failures = len(errors)
        record_cleanup_failure(
            errors, "label bootout failed", lambda: bootout_job_label(job, deadline)
        )
        if len(errors) > failures:
            retain_job_root(errors, job)
            return
    record_cleanup_failure(errors, removal_label, lambda: remove_job_root(job.root))


def confirm_job_absent(
    job: LaunchdJob,
    deadline: float | None,
    bootout_confirmed: bool = False,
) -> None:
    if bootout_confirmed:
        return
    cleanup_by = cleanup_deadline(
        deadline, CONTAINMENT_ABSENCE_RESERVE_SECONDS
    )
    while True:
        if time.monotonic() >= cleanup_by:
            raise SimulatorLifecycleError("launchd containment cleanup incomplete")
        try:
            result = launchctl_retry(["print", job.service], cleanup_by)
        except SimulatorLifecycleError as error:
            if (
                time.monotonic() >= cleanup_by
                or safe_exception_text(error)
                == "launchd containment deadline expired"
            ):
                raise SimulatorLifecycleError(
                    "launchd containment cleanup incomplete"
                ) from error
            raise
        if service_is_absent(result):
            return
        elif result.returncode:
            raise SimulatorLifecycleError(
                f"launchd disappearance check exited {result.returncode}"
            )
        wait = bounded_wait(cleanup_by, DESCENDANT_POLL_SECONDS)
        if wait <= 0:
            raise SimulatorLifecycleError("launchd containment cleanup incomplete")
        time.sleep(wait)


def coalition_signal_refusal(
    identity: ProcessIdentity, requested: signal.Signals
) -> str | None:
    if identity.audit_token is None:
        return "audit token unavailable"
    error = audit_token_signal_error(identity.audit_token, requested)
    if error == 0:
        return None
    return errno.errorcode.get(error, f"error {error}")


def coalition_member_detail(
    identity: ProcessIdentity, coalition_id: int, deadline: float
) -> str | None:
    """Describe a member, or return None once its pid names another process."""
    detail = deadline_call(
        lambda: darwin_process_detail(identity.pid),
        deadline,
        "Darwin coalition member lookup deadline expired",
    )
    current = coalition_member_identity(identity.pid, coalition_id, deadline)
    return detail if current == identity else None


def signal_coalition_member(
    identity: ProcessIdentity,
    coalition_id: int,
    requested: signal.Signals,
    deadline: float,
) -> str | None:
    """Signal one unchanged member and describe it if it refused."""
    require_census_budget(deadline)
    current = coalition_member_identity(identity.pid, coalition_id, deadline)
    if current != identity:
        return None
    reason = coalition_signal_refusal(identity, requested)
    require_census_budget(deadline)
    if reason is None:
        return None
    detail = coalition_member_detail(identity, coalition_id, deadline)
    if detail is None:
        return None
    return f"{detail} refused {requested.name} with {reason}"


def signal_census_members(
    members: list[ProcessIdentity],
    coalition_id: int,
    requested: signal.Signals,
    deadline: float,
    refusals: list[str],
) -> None:
    # A refusal must not shield later members. The census lists the newest
    # process first, so xcodebuild follows the helpers it started.
    for identity in members:
        refusal = signal_coalition_member(identity, coalition_id, requested, deadline)
        if refusal is not None:
            refusals.append(refusal)


def coalition_refusal_text(refusals: list[str]) -> str:
    shown = ", ".join(refusals[:COALITION_MEMBER_DETAIL_LIMIT])
    hidden = len(refusals) - COALITION_MEMBER_DETAIL_LIMIT
    more = f", {hidden} more" if hidden > 0 else ""
    return f"signaller uid {os.getuid()} euid {os.geteuid()}: {shown}{more}"


def signal_coalition_members(
    coalition_id: int, requested: signal.Signals, deadline: float
) -> None:
    refusals: list[str] = []
    try:
        members = coalition_members(coalition_id, deadline)
        signal_census_members(members, coalition_id, requested, deadline, refusals)
    except SimulatorLifecycleError as error:
        if refusals:
            raise SimulatorLifecycleError(
                f"{safe_exception_text(error)}; {coalition_refusal_text(refusals)}"
            ) from error
        raise
    if refusals:
        raise SimulatorLifecycleError(
            "identity-bound coalition signal failed: "
            f"{coalition_refusal_text(refusals)}"
        )


def kill_drain_round(
    members: list[ProcessIdentity],
    coalition_id: int,
    deadline: float,
    refusals: list[str],
) -> None:
    # Refusals describe the latest round, so a drain failure names the
    # members that persisted. A round cut short by the deadline before any
    # refusal keeps the previous round's list.
    current: list[str] = []
    try:
        signal_census_members(members, coalition_id, signal.SIGKILL, deadline, current)
    except SimulatorLifecycleError:
        if current:
            refusals[:] = current
        raise
    refusals[:] = current


def drain_coalition_rounds(
    coalition_id: int, deadline: float, refusals: list[str]
) -> None:
    empty_since: float | None = None
    while time.monotonic() < deadline:
        members = coalition_members(coalition_id, deadline)
        now = time.monotonic()
        if members:
            empty_since = None
            kill_drain_round(members, coalition_id, deadline, refusals)
        else:
            empty_since = empty_since or now
            if now - empty_since >= DESCENDANT_QUIESCENCE_SECONDS:
                return
        wait = bounded_wait(deadline, DESCENDANT_POLL_SECONDS)
        if wait > 0:
            time.sleep(wait)
    raise SimulatorLifecycleError("coalition cleanup incomplete")


def drain_coalition(coalition_id: int, deadline: float) -> None:
    refusals: list[str] = []
    try:
        drain_coalition_rounds(coalition_id, deadline, refusals)
    except SimulatorLifecycleError as error:
        if refusals:
            raise SimulatorLifecycleError(
                f"{safe_exception_text(error)}; {coalition_refusal_text(refusals)}"
            ) from error
        raise


def require_vacated_coalition(coalition_id: int, deadline: float) -> None:
    # launchd bootout can kill members this process could not; give those
    # kills a moment to finish before naming the survivors.
    wait_by = min(deadline, time.monotonic() + COALITION_VACANCY_WAIT_SECONDS)
    survivors = coalition_members(coalition_id, deadline)
    while survivors and time.monotonic() < wait_by:
        time.sleep(bounded_wait(wait_by, DESCENDANT_POLL_SECONDS))
        survivors = coalition_members(coalition_id, deadline)
    if not survivors:
        return
    details = [
        coalition_member_detail(identity, coalition_id, deadline)
        or f"pid {identity.pid} exited"
        for identity in survivors[:COALITION_MEMBER_DETAIL_LIMIT]
    ]
    raise SimulatorLifecycleError(
        f"coalition members survived bootout ({len(survivors)}): "
        f"{', '.join(details)}"
    )


def cleanup_deadline(
    deadline: float | None, maximum: float = CLEANUP_RESERVE_SECONDS
) -> float:
    cleanup_by = time.monotonic() + maximum
    return cleanup_by if deadline is None else min(deadline, cleanup_by)


def containment_cleanup_deadlines(
    confirmation_by: float, signal_cap: float | None = None
) -> ContainmentCleanupDeadlines:
    bootout_cleanup_by = (
        confirmation_by - CONTAINMENT_ABSENCE_RESERVE_SECONDS
    )
    bootout_by = (
        bootout_cleanup_by - CONTAINMENT_BOOTOUT_CLEANUP_RESERVE_SECONDS
    )
    drain_by = bootout_by - CONTAINMENT_BOOTOUT_RESERVE_SECONDS
    signal_by = drain_by - CONTAINMENT_DRAIN_RESERVE_SECONDS
    if signal_cap is not None:
        signal_by = min(signal_by, signal_cap)
    return ContainmentCleanupDeadlines(
        signal_by, drain_by, bootout_by, bootout_cleanup_by, confirmation_by
    )


def record_containment_signals(
    errors: list[str], coalition_id: int, deadline: float
) -> None:
    phases = [(signal.SIGINT, 0.05), (signal.SIGTERM, 0.1)]
    if hasattr(signal, "SIGINFO"):
        phases.insert(0, (signal.SIGINFO, 0.02))
    for requested, pause in phases:
        record_cleanup_failure(
            errors,
            f"{requested.name} signal failed",
            lambda requested=requested: signal_coalition_members(
                coalition_id, requested, deadline
            ),
        )
        pause_before_cleanup(deadline, pause)


def record_containment_finalization(
    errors: list[str],
    job: LaunchdJob,
    coalition_id: int | None,
    deadlines: ContainmentCleanupDeadlines,
) -> None:
    bootout_confirmed = False

    def unload_job() -> None:
        nonlocal bootout_confirmed
        bootout_job(job, deadlines.bootout_by, deadlines.bootout_cleanup_by)
        bootout_confirmed = True

    drained = len(errors)
    if coalition_id is not None:
        record_cleanup_failure(
            errors,
            "coalition drain failed",
            lambda: drain_coalition(coalition_id, deadlines.drain_by),
        )
    drain_failed = len(errors) > drained
    record_cleanup_failure(
        errors,
        "bootout failed",
        unload_job,
    )
    record_cleanup_failure(
        errors,
        "absence confirmation failed",
        lambda: confirm_job_absent(
            job, deadlines.confirmation_by, bootout_confirmed
        ),
    )
    # Job absence names the launchd label only; after a failed drain, the
    # coalition census says whether any member outlived the job.
    if coalition_id is not None and drain_failed:
        record_cleanup_failure(
            errors,
            "coalition vacancy check failed",
            lambda: require_vacated_coalition(
                coalition_id, deadlines.confirmation_by
            ),
        )


def abort_containment_handshake(
    job: LaunchdJob,
    coalition_id: int | None,
    deadline: float | None,
    cleanup_maximum: float = CLEANUP_RESERVE_SECONDS,
) -> None:
    cleanup_by = cleanup_deadline(deadline, cleanup_maximum)
    deadlines = containment_cleanup_deadlines(cleanup_by)
    errors: list[str] = []
    try:
        record_containment_finalization(errors, job, coalition_id, deadlines)
    finally:
        untrack_contained_job(job)
    detail = cleanup_error_text(errors)
    if detail is not None:
        raise SimulatorLifecycleError(detail)


def cleanup_coalition_id(
    job: LaunchdJob, deadlines: ContainmentCleanupDeadlines
) -> int:
    try:
        return job_coalition_id(job)
    except SimulatorLifecycleError as error:
        errors: list[str] = []
        record_containment_finalization(errors, job, None, deadlines)
        append_cleanup_errors(error, "containment finalization failed", errors)
        raise


INSTRUMENTS_REFUSAL_PREFIX_RE = re.compile(
    r"^(?:(?:SIGINFO|SIGINT|SIGTERM) signal failed: identity-bound coalition "
    r"signal failed: |coalition drain failed: coalition cleanup incomplete; )"
    r"signaller uid \d+ euid \d+: "
)
INSTRUMENTS_REFUSAL_ENTRY_RE = re.compile(
    r"^pid \d+ '/private/var/db/com\.apple\.xpc\.roleaccountd\.staging/exec/"
    r"[^']+\.xpc/Contents/MacOS/com\.apple\.dt\.instruments\."
    r"(?:dtsecurity|dtarbiter)' uid 0 ruid 0 svuid 0 refused "
    r"(?:SIGINFO|SIGINT|SIGTERM|SIGKILL) with EPERM$"
)


def is_instruments_roleaccount_refusal(error: str) -> bool:
    match = INSTRUMENTS_REFUSAL_PREFIX_RE.match(error)
    if match is None:
        return False
    entries = error[match.end() :].split(", ")
    return bool(entries) and all(
        INSTRUMENTS_REFUSAL_ENTRY_RE.fullmatch(entry) is not None
        for entry in entries
    )


def prune_vacated_instruments_refusals(errors: list[str]) -> list[str]:
    # Xcode 26.6 spawns root-owned Instruments XPC helpers (dtsecurity/dtarbiter)
    # under roleaccountd inside the xcodebuild coalition. If they refuse user
    # signals with EPERM and then vacate cleanly (no bootout, absence, vacancy,
    # or other refusal errors), do not turn a passing test run into exit 127.
    if errors and all(is_instruments_roleaccount_refusal(item) for item in errors):
        return []
    return errors


def cleanup_contained_job(
    job: LaunchdJob, deadline: float | None, _signal_root: bool
) -> None:
    untrack_contained_job(job)
    cleanup_by = cleanup_deadline(deadline, CONTAINED_JOB_CLEANUP_SECONDS)
    deadlines = containment_cleanup_deadlines(cleanup_by)
    coalition_id = cleanup_coalition_id(job, deadlines)
    errors: list[str] = []
    record_containment_signals(errors, coalition_id, deadlines.signal_by)
    record_containment_finalization(errors, job, coalition_id, deadlines)
    detail = cleanup_error_text(prune_vacated_instruments_refusals(errors))
    if detail is not None:
        raise SimulatorLifecycleError(detail)


def lifecycle_cleanup_error(
    job: LaunchdJob, deadline: float | None, _signal_root: bool
) -> str | None:
    try:
        cleanup_by = cleanup_deadline(deadline, LIFECYCLE_CLEANUP_SECONDS)
        teardown_by = reserved_deadline(cleanup_by, CLEANUP_RESERVE_SECONDS)
        assert teardown_by is not None
        deadlines = containment_cleanup_deadlines(cleanup_by, teardown_by)
        coalition_id = cleanup_coalition_id(job, deadlines)
        errors: list[str] = []
        record_containment_signals(errors, coalition_id, deadlines.signal_by)
        record_containment_finalization(errors, job, coalition_id, deadlines)
        return cleanup_error_text(prune_vacated_instruments_refusals(errors))
    finally:
        untrack_contained_job(job)


def record_lifecycle_cleanup(
    errors: list[str], job: LaunchdJob, deadline: float | None, signal_root: bool
) -> None:
    try:
        detail = lifecycle_cleanup_error(job, deadline, signal_root)
    except BaseException as error:
        errors.append(safe_exception_text(error))
    else:
        if detail is not None:
            errors.append(detail)


def job_output(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return ""
    except UnicodeDecodeError as error:
        raise SimulatorLifecycleError(f"invalid UTF-8 command output in {path.name}") from error


def wait_for_job_status(
    job: LaunchdJob,
    timeout: float,
    wall_deadline: float | None = None,
    cleanup_reserve: float = CLEANUP_RESERVE_SECONDS,
) -> int | None:
    deadline = time.monotonic() + timeout
    observation_deadline = reserved_deadline(wall_deadline, cleanup_reserve)
    if observation_deadline is not None:
        deadline = min(deadline, observation_deadline)
    while time.monotonic() < deadline:
        returncode = job_status(job, deadline)
        if returncode is not None:
            return returncode
        time.sleep(bounded_wait(deadline, DESCENDANT_POLL_SECONDS))
    return None


def wait_for_direct_status(
    job: DirectJob,
    timeout: float,
    wall_deadline: float | None = None,
    cleanup_reserve: float = CLEANUP_RESERVE_SECONDS,
) -> int | None:
    deadline = time.monotonic() + timeout
    observation_deadline = reserved_deadline(wall_deadline, cleanup_reserve)
    if observation_deadline is not None:
        deadline = min(deadline, observation_deadline)
    while time.monotonic() < deadline:
        returncode = direct_job_status(job, deadline)
        if returncode is not None:
            return returncode
        time.sleep(bounded_wait(deadline, DESCENDANT_POLL_SECONDS))
    return None


def signal_direct_identity(
    identity: ProcessIdentity,
    requested: signal.Signals,
    deadline: float,
    peer_descriptor: int = -1,
) -> bool:
    if LIBPROC is None:
        return signal_linux_direct_identity(identity, requested, deadline)
    if identity.audit_token is not None and signal_audit_token(
        identity.audit_token, requested
    ):
        return True
    current = current_direct_identity(identity, deadline, peer_descriptor)
    if current is None:
        return False
    return (
        current.audit_token is not None
        and signal_audit_token(current.audit_token, requested)
    )


def signal_linux_direct_identity(
    identity: ProcessIdentity, requested: signal.Signals, deadline: float
) -> bool:
    pidfd_open = getattr(os, "pidfd_open", None)
    pidfd_send_signal = getattr(signal, "pidfd_send_signal", None)
    if pidfd_open is None or pidfd_send_signal is None:
        raise SimulatorLifecycleError("Linux identity-bound signaling is unavailable")
    try:
        descriptor = pidfd_open(identity.pid, 0)
    except ProcessLookupError:
        return False
    except OSError as error:
        raise SimulatorLifecycleError("Linux identity handle unavailable") from error
    try:
        current = current_direct_identity(identity, deadline)
        if current is None:
            result = False
        else:
            try:
                pidfd_send_signal(descriptor, requested, None, 0)
                result = True
            except ProcessLookupError:
                result = False
            except OSError as error:
                raise SimulatorLifecycleError("Linux identity-bound signal failed") from error
    except BaseException as error:
        cleanup_errors: list[str] = []
        record_cleanup_failure(
            cleanup_errors, "pidfd close failed", lambda: os.close(descriptor)
        )
        append_cleanup_errors(error, "Linux identity cleanup error", cleanup_errors)
        raise
    try:
        os.close(descriptor)
    except OSError as error:
        raise SimulatorLifecycleError(
            "Linux identity handle cleanup failed: "
            f"{safe_exception_text(error)}"
        ) from error
    return result


def signal_direct_target(
    job: DirectJob, requested: signal.Signals, deadline: float
) -> None:
    target = job.channel.target
    peer = job.channel.target_peer
    descriptor = direct_descriptor(peer)
    if target is None or signal_direct_identity(target, requested, deadline, descriptor):
        return
    if current_direct_identity(target, deadline, descriptor) is not None:
        raise SimulatorLifecycleError("identity-bound direct target signal failed")


def signal_direct_descendants(
    job: DirectJob, requested: signal.Signals, deadline: float
) -> None:
    for identity in live_direct_descendants(job, deadline):
        require_census_budget(deadline)
        if signal_direct_identity(identity, requested, deadline):
            continue
        current = current_direct_identity(identity, deadline)
        if current is not None and same_direct_process(current, identity):
            raise SimulatorLifecycleError("identity-bound direct signal failed")


def force_direct_wrapper_exit(job: DirectJob, deadline: float) -> None:
    if job.process.poll() is not None:
        return
    peer = job.channel.wrapper_peer
    descriptor = direct_descriptor(peer)
    if signal_direct_identity(job.identity, signal.SIGKILL, deadline, descriptor):
        return
    if current_direct_identity(job.identity, deadline, descriptor) is not None:
        raise SimulatorLifecycleError("identity-bound direct wrapper signal failed")


def reap_direct_wrapper(job: DirectJob, deadline: float) -> None:
    if job.process.poll() is not None:
        return
    reap_process_with_grace(
        job.process,
        deadline,
        job.wrapper_reap_seconds,
        "direct wrapper reap deadline expired",
        "direct wrapper reap timed out",
    )


def record_direct_cleanup(
    errors: list[str], operation: Callable[[], object]
) -> object | None:
    try:
        return operation()
    except BaseException as error:
        errors.append(safe_exception_text(error))
        return None


def direct_cleanup_observation(
    job: DirectJob, deadline: float, errors: list[str]
) -> tuple[set[ProcessIdentity], bool]:
    try:
        pump_direct_channel(job.channel, deadline)
    except BaseException as error:
        errors.append(safe_exception_text(error))
    try:
        live = {
            current
            for identity in direct_descendant_census(job, deadline)
            if (current := current_direct_identity(identity, deadline)) is not None
        }
        return live, True
    except BaseException as error:
        errors.append(safe_exception_text(error))
        return job.channel.descendants.copy(), False


def direct_target_is_live(job: DirectJob, deadline: float) -> bool:
    target = job.channel.target
    return (
        target is not None
        and current_direct_identity(
            target, deadline, direct_descriptor(job.channel.target_peer)
        ) is not None
    )


def drain_direct_job(job: DirectJob, deadline: float, errors: list[str]) -> None:
    empty_since: float | None = None
    while time.monotonic() < deadline:
        live, observed = direct_cleanup_observation(job, deadline, errors)
        for identity in live:
            record_direct_cleanup(
                errors,
                lambda identity=identity: signal_direct_identity(
                    identity, signal.SIGKILL, deadline
                ),
            )
        record_direct_cleanup(
            errors, lambda: signal_direct_target(job, signal.SIGKILL, deadline)
        )
        now = time.monotonic()
        target_live = record_direct_cleanup(
            errors, lambda: direct_target_is_live(job, deadline)
        )
        if observed and not live and target_live is False:
            empty_since = empty_since or now
            if now - empty_since >= DESCENDANT_QUIESCENCE_SECONDS:
                return
        else:
            empty_since = None
        time.sleep(bounded_wait(deadline, DESCENDANT_POLL_SECONDS))
    errors.append("direct process cleanup incomplete")


def cleanup_direct_job(
    job: DirectJob,
    deadline: float | None,
    signal_root: bool,
) -> None:
    cleanup_by = cleanup_deadline(deadline, DIRECT_IDENTITY_READ_SECONDS)
    observation_by = cleanup_by - job.wrapper_reap_seconds
    errors: list[str] = []
    try:
        if signal_root:
            phases = [(signal.SIGINT, 0.05), (signal.SIGTERM, 0.1)]
            if hasattr(signal, "SIGINFO"):
                phases.insert(0, (signal.SIGINFO, 0.02))
            for requested, pause in phases:
                record_direct_cleanup(
                    errors,
                    lambda requested=requested: pump_direct_channel(
                        job.channel, observation_by
                    ),
                )
                record_direct_cleanup(
                    errors,
                    lambda requested=requested: signal_direct_target(
                        job, requested, observation_by
                    ),
                )
                record_direct_cleanup(
                    errors,
                    lambda requested=requested: signal_direct_descendants(
                        job, requested, observation_by
                    ),
                )
                time.sleep(bounded_wait(observation_by, pause))
        drain_direct_job(job, observation_by, errors)
    finally:
        untrack_direct_child(job.process)
        record_direct_cleanup(
            errors, lambda: force_direct_wrapper_exit(job, cleanup_by)
        )
        record_direct_cleanup(errors, lambda: reap_direct_wrapper(job, cleanup_by))
        record_direct_cleanup(errors, lambda: close_direct_channel(job.channel))
    if errors:
        raise SimulatorLifecycleError("; ".join(dict.fromkeys(errors)))


def write_timeout_evidence(
    args: argparse.Namespace,
    attempt: int,
    classification: str,
    timeout_reason: str,
    started: float,
    process_evidence: str,
) -> None:
    content = "\n".join(
        [
            f"attempt={attempt}",
            f"classification={classification}",
            timeout_reason,
            f"elapsed={time.monotonic() - started:.1f}s",
            "",
            process_evidence,
        ]
    )
    paths = (
        args.diagnostics_dir / "timeout.txt",
        args.diagnostics_dir / f"attempt-{attempt}-timeout.txt",
    )
    errors: list[OSError] = []
    for path in paths:
        try:
            write_text_bounded(path, content, evidence_write_deadline())
        except OSError as error:
            errors.append(error)
    if errors:
        raise errors[0]


def terminate_bounded_writer(
    process: subprocess.Popen[bytes], deadline: float, label: str
) -> None:
    if process.poll() is not None:
        return
    errors: list[str] = []
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        # A writer that exits after poll() leaves an unreaped session leader
        # as its group's only member, and Darwin answers EPERM, not ESRCH.
        # The reap below still reports a writer that outlives the deadline.
        pass
    except BaseException as error:
        errors.append(f"kill failed: {safe_exception_text(error)}")
    timeout = bounded_wait(deadline, EVIDENCE_WRITER_CLEANUP_SECONDS)
    try:
        process.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        errors.append("could not be terminated")
    except BaseException as error:
        errors.append(f"reap failed: {safe_exception_text(error)}")
    if errors:
        raise OSError(f"{label} writer {'; '.join(errors)}")


def append_bounded_writer_cleanup(
    error: BaseException,
    process: subprocess.Popen[bytes],
    deadline: float,
    label: str,
) -> None:
    errors: list[str] = []
    record_cleanup_failure(
        errors, "", lambda: terminate_bounded_writer(process, deadline, label)
    )
    streams: list[tuple[str, object]] = []
    for stream_label in ("stdin", "stderr"):
        try:
            stream = getattr(process, stream_label)
        except BaseException as stream_error:
            errors.append(
                f"{stream_label} access failed: "
                f"{safe_exception_text(stream_error)}"
            )
            continue
        streams.append((stream_label, stream))
    for stream_label, stream in streams:
        if stream is not None:
            record_cleanup_failure(errors, f"{stream_label} close failed", stream.close)
    append_cleanup_errors(error, f"{label} writer cleanup failed", errors)


def communicate_bounded_writer(
    process: subprocess.Popen[bytes], content: bytes, deadline: float, label: str
) -> bytes:
    write_timeout = deadline - time.monotonic() - EVIDENCE_WRITER_CLEANUP_SECONDS
    try:
        if write_timeout <= 0:
            raise subprocess.TimeoutExpired(process.args, 0)
        _, stderr = process.communicate(content, timeout=write_timeout)
        return stderr
    except subprocess.TimeoutExpired as cause:
        error = OSError(f"{label} write deadline expired")
        append_bounded_writer_cleanup(error, process, deadline, label)
        raise error from cause
    except BaseException as error:
        append_bounded_writer_cleanup(error, process, deadline, label)
        raise


# The timeout evidence writer child runs this short program instead of the
# runner. Starting the runner compiles all of it: 0.1 to 0.2 s on an idle host,
# and more than the writer's 0.95 s grant at load 30 to 50, which turned a
# timeout into an evidence failure (R54-APB08). This program starts in about
# 0.02 s. Its error text follows safe_os_error_text.
EVIDENCE_WRITER_PROGRAM = f"""\
import os
import sys

if len(sys.argv) != 2:
    print("invalid evidence-writer arguments", file=sys.stderr)
    raise SystemExit({EVIDENCE_FAILURE})
try:
    content = sys.stdin.buffer.read()
    with open(sys.argv[1], "wb") as stream:
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
except OSError as error:
    if type(error.errno) is int and type(error.strerror) is str:
        detail = "[Errno %d] %s" % (error.errno, error.strerror)
        if type(error.filename) is str:
            detail += ": " + error.filename
        print(detail, file=sys.stderr)
    raise SystemExit({EVIDENCE_FAILURE})
"""

# The containment acknowledgement writer and its directory synchronization
# children run the two short programs below instead of the runner, for the
# same reason as the evidence writer. At load 104 and above a whole-runner
# start outlasted the setup grant, and the attempt failed as a containment
# setup or cleanup failure instead of keeping its class (R54-APB08 stage 2).
# The writer checks only the temporary file it writes. The parent's commit
# checks the directory, the destination and the temporary file again before
# the rename. Only descriptor calls can fail with an OSError here, so the
# error text is the errno text that safe_os_error_text gives, with no path.
BOUNDED_CHILD_SUPPORT = f"""\
import os
import stat
import sys


def fail(detail):
    print(detail, file=sys.stderr)
    raise SystemExit({PRETEST_INFRASTRUCTURE_FAILURE})


def os_error_text(error):
    return "[Errno %d] %s" % (error.errno, error.strerror)
"""

ATOMIC_WRITER_PROGRAM = BOUNDED_CHILD_SUPPORT + """\


def validate_temporary(name, descriptor, directory):
    try:
        opened = os.fstat(descriptor)
        named = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except OSError:
        fail("untrusted atomic temporary file")
    trusted = (
        stat.S_ISREG(opened.st_mode)
        and opened.st_uid == os.geteuid()
        and opened.st_nlink == 1
        and (opened.st_dev, opened.st_ino) == (named.st_dev, named.st_ino)
    )
    if not trusted:
        fail("untrusted atomic temporary file")


if len(sys.argv) != 4 or not (sys.argv[2].isdigit() and sys.argv[3].isdigit()):
    fail("invalid atomic-writer arguments")
name, descriptor, directory = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
try:
    content = memoryview(sys.stdin.buffer.read())
    validate_temporary(name, descriptor, directory)
    while content:
        content = content[os.write(descriptor, content):]
    os.fsync(descriptor)
    validate_temporary(name, descriptor, directory)
except OSError as error:
    fail(os_error_text(error))
"""

DIRECTORY_SYNC_PROGRAM = BOUNDED_CHILD_SUPPORT + """\


if len(sys.argv) != 2 or not sys.argv[1].isdigit():
    fail("invalid directory-sync arguments")
try:
    os.fsync(int(sys.argv[1]))
except OSError as error:
    fail(os_error_text(error))
"""


def isolated_child_command(program: str, *arguments: str) -> list[str]:
    # Isolated mode and no site import keep the start short and free of the
    # caller's Python environment.
    return [sys.executable, "-I", "-S", "-c", program, *arguments]


def bounded_writer_command(path: Path, write: AtomicWrite | None) -> list[str]:
    if write is None:
        # Only the timeout evidence writer has no atomic write.
        return isolated_child_command(EVIDENCE_WRITER_PROGRAM, str(path))
    return isolated_child_command(
        ATOMIC_WRITER_PROGRAM,
        write.temporary_name,
        str(descriptor_number(write.descriptor)),
        str(descriptor_number(write.directory_descriptor)),
    )


def bounded_atomic_commit(
    write: AtomicWrite, deadline: float, label: str
) -> None:
    if time.monotonic() >= deadline:
        raise OSError(f"{label} write deadline expired")
    commit_atomic_write(write, deadline, f"{label} directory synchronization")


def sync_atomic_directory_bounded(
    write: AtomicWrite, deadline: float, label: str
) -> None:
    remaining = deadline - time.monotonic()
    if remaining <= EVIDENCE_WRITER_CLEANUP_SECONDS:
        raise OSError(f"{label} deadline expired")
    command = isolated_child_command(
        DIRECTORY_SYNC_PROGRAM, str(descriptor_number(write.directory_descriptor))
    )
    process = subprocess.Popen(
        command,
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        start_new_session=True,
        pass_fds=(descriptor_number(write.directory_descriptor),),
    )
    stderr = communicate_bounded_writer(process, b"", deadline, label)
    if process.returncode != 0:
        message = stderr.decode("utf-8", "replace").strip()
        raise OSError(message or f"{label} failed")


def write_bytes_bounded(
    path: Path,
    content: bytes,
    deadline: float,
    writer_argument: str,
    label: str,
) -> None:
    remaining = deadline - time.monotonic()
    if remaining <= EVIDENCE_WRITER_CLEANUP_SECONDS:
        raise OSError(f"{label} write deadline expired")
    write = open_atomic_write(path) if writer_argument == ATOMIC_WRITER_ARGUMENT else None
    command = bounded_writer_command(path, write)
    primary_error: BaseException | None = None
    try:
        process = subprocess.Popen(
            command,
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            start_new_session=True,
            pass_fds=(
                ()
                if write is None
                else (
                    descriptor_number(write.descriptor),
                    descriptor_number(write.directory_descriptor),
                )
            ),
        )
        stderr = communicate_bounded_writer(process, content, deadline, label)
        if process.returncode != 0:
            message = stderr.decode("utf-8", "replace").strip()
            raise OSError(message or f"{label} writer failed")
        if write is not None:
            bounded_atomic_commit(write, deadline, label)
    except BaseException as error:
        primary_error = error
        raise
    finally:
        if write is not None:
            close_atomic_write(write, primary_error, deadline, label)


def write_text_bounded(path: Path, content: str, deadline: float) -> None:
    write_bytes_bounded(
        path,
        content.encode("utf-8"),
        deadline,
        EVIDENCE_WRITER_ARGUMENT,
        "timeout evidence",
    )


def read_job_bytes_now(path: Path, offset: int) -> tuple[bytes, int]:
    try:
        with path.open("rb") as stream:
            stream.seek(offset)
            content = stream.read(ATTEMPT_OUTPUT_CHUNK_BYTES)
    except FileNotFoundError:
        return b"", offset
    return content, offset + len(content)


def read_job_bytes(
    path: Path, offset: int, deadline: float | None = None
) -> tuple[bytes, int]:
    return deadline_call(
        lambda: read_job_bytes_now(path, offset),
        deadline,
        "attempt output read deadline expired",
    )


def writer_file_descriptor(writer: Callable[[str], object]) -> int | None:
    owner = getattr(writer, "__self__", None)
    if owner is None:
        return None
    try:
        descriptor = owner.fileno()
    except (AttributeError, OSError):
        return None
    return descriptor if isinstance(descriptor, int) else None


def write_text_now(writer: Callable[[str], object], content: str) -> bool:
    descriptor = writer_file_descriptor(writer)
    if descriptor is None:
        writer(content)
        return False
    remaining = memoryview(content.encode("utf-8"))
    while remaining:
        written = os.write(descriptor, remaining)
        if written <= 0:
            raise OSError("attempt output write made no progress")
        remaining = remaining[written:]
    return True


def write_attempt_output(
    writer: Callable[[str], object], content: str, deadline: float | None
) -> tuple[bool, bool]:
    try:
        raw_write = deadline_call(
            lambda: write_text_now(writer, content),
            deadline,
            "attempt output write deadline expired",
        )
    except OperationDeadlineExpired:
        return False, False
    return True, raw_write


def publish_attempt_output(
    content: str,
    log: TextIO,
    evidence_errors: list[OSError],
    deadline: float | None = None,
) -> bool:
    if not content:
        return True
    if deadline is not None and time.monotonic() >= deadline:
        return False
    if not evidence_errors:
        try:
            written, _ = write_attempt_output(log.write, content, deadline)
            if not written:
                return False
        except OSError as error:
            evidence_errors.append(error)
    written, raw_write = write_attempt_output(sys.stdout.write, content, deadline)
    if not written:
        return False
    if raw_write:
        return True
    try:
        deadline_call(
            sys.stdout.flush, deadline, "attempt output flush deadline expired"
        )
    except OperationDeadlineExpired:
        return False
    return True


def attempt_stop_deadline(args: argparse.Namespace, run_started: float) -> float:
    wall_deadline = getattr(args, "wall_deadline", run_started + args.wall_timeout)
    return wall_deadline - CONTAINED_JOB_CLEANUP_SECONDS - TIMEOUT_EVIDENCE_SECONDS


def observe_attempt(
    job: LaunchdJob,
    args: argparse.Namespace,
    run_started: float,
    log: TextIO,
    evidence_errors: list[OSError],
) -> tuple[int | None, str, str | None]:
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    raw_output = bytearray()
    offset = 0
    last_output = time.monotonic()
    stop_deadline = attempt_stop_deadline(args, run_started)
    returncode: int | None = None
    timeout_reason: str | None = None
    while True:
        now = time.monotonic()
        if now >= stop_deadline:
            timeout_reason = f"wall-timeout={args.wall_timeout:g}s"
            break
        try:
            returncode = job_status(job, stop_deadline)
            chunk, next_offset = read_job_bytes(
                job.stdout_path, offset, stop_deadline
            )
        except OperationDeadlineExpired:
            timeout_reason = f"wall-timeout={args.wall_timeout:g}s"
            break
        offset = next_offset
        final_chunk = returncode is not None and len(chunk) < ATTEMPT_OUTPUT_CHUNK_BYTES
        if chunk:
            raw_output.extend(chunk)
            last_output = time.monotonic()
        content = decoder.decode(chunk, final=final_chunk)
        if not publish_attempt_output(content, log, evidence_errors, stop_deadline):
            timeout_reason = f"wall-timeout={args.wall_timeout:g}s"
            break
        if final_chunk:
            break
        now = time.monotonic()
        if now >= stop_deadline:
            timeout_reason = f"wall-timeout={args.wall_timeout:g}s"
            break
        if now - last_output >= args.idle_timeout:
            timeout_reason = f"idle-timeout={args.idle_timeout:g}s"
            break
        wait = bounded_wait(stop_deadline, min(0.05, args.idle_timeout / 4))
        if wait > 0:
            time.sleep(wait)
    return returncode, raw_output.decode("utf-8", "replace"), timeout_reason


def evidence_failed(evidence_errors: list[OSError]) -> bool:
    if not evidence_errors:
        return False
    report_stderr_error(evidence_errors[0], "classification=evidence-write-failure; ")
    return True


def remaining_wall_budget(args: argparse.Namespace) -> float | None:
    deadline = getattr(args, "wall_deadline", None)
    return None if deadline is None else deadline - time.monotonic()


def process_evidence_deadline(wall_deadline: float | None) -> float:
    evidence_deadline = time.monotonic() + TIMEOUT_EVIDENCE_SECONDS
    if wall_deadline is None:
        return evidence_deadline
    return min(evidence_deadline, wall_deadline - CONTAINED_JOB_CLEANUP_SECONDS)


def evidence_write_deadline() -> float:
    return time.monotonic() + EVIDENCE_WRITE_SECONDS


def lifecycle_timeout(
    args: argparse.Namespace, label: str, requested: float | None
) -> float:
    configured = requested or getattr(args, "simulator_timeout", 120.0)
    remaining = remaining_wall_budget(args)
    cleanup_reserve = (
        LIFECYCLE_CLEANUP_SECONDS if sys.platform == "darwin" else CLEANUP_RESERVE_SECONDS
    )
    available = None if remaining is None else remaining - cleanup_reserve
    if available is not None and available <= 0:
        raise SimulatorLifecycleError(f"wall timeout exhausted before {label}")
    return configured if available is None else min(configured, available)


def direct_lifecycle_process(
    command: list[str], timeout: float, deadline: float | None
) -> LifecycleOutcome:
    job = spawn_direct_job(command, deadline)
    completion = complete_direct_job(job, timeout, deadline)
    stderr = completion.stderr
    if completion.cleanup_error is not None:
        stderr += f"\ndirect cleanup error: {completion.cleanup_error}\n"
        if completion.returncode == 0:
            raise SimulatorLifecycleError(completion.cleanup_error)
    if completion.returncode is None:
        raise subprocess.TimeoutExpired(command, timeout, completion.stdout, stderr)
    return LifecycleOutcome(command, completion.returncode, completion.stdout, stderr)


def complete_direct_job(
    job: DirectJob,
    timeout: float,
    deadline: float | None,
    cleanup_reserve: float = CLEANUP_RESERVE_SECONDS,
) -> DirectCompletion:
    cleanup_attempted = False
    cleanup_errors: list[str] = []
    try:
        returncode = wait_for_direct_status(job, timeout, deadline, cleanup_reserve)
        with TerminationDeferred():
            cleanup_attempted = True
            try:
                cleanup_direct_job(job, deadline, returncode is None)
            except SimulatorLifecycleError as error:
                cleanup_errors.append(safe_exception_text(error))
        stdout = job_output(job.stdout_path)
        stderr = job_output(job.stderr_path)
    except BaseException as error:
        with TerminationDeferred():
            if not cleanup_attempted and job.root.exists():
                record_cleanup_failure(
                    cleanup_errors,
                    "",
                    lambda: cleanup_direct_job(job, deadline, True),
                )
            record_cleanup_failure(
                cleanup_errors, "job root removal failed", lambda: remove_job_root(job.root)
            )
            append_cleanup_errors(error, "direct cleanup error", cleanup_errors)
        raise
    try:
        with TerminationDeferred():
            record_cleanup_failure(
                cleanup_errors, "job root removal failed", lambda: remove_job_root(job.root)
            )
    except BaseException as error:
        append_cleanup_errors(error, "direct cleanup error", cleanup_errors)
        raise
    return DirectCompletion(
        returncode, stdout, stderr, cleanup_error_text(cleanup_errors)
    )


def contained_lifecycle_process(
    command: list[str], timeout: float, deadline: float | None
) -> LifecycleOutcome:
    job = spawn_contained_job(
        command,
        False,
        deadline,
        bootstrap_maximum=LIFECYCLE_BOOTSTRAP_SECONDS,
        cleanup_reserve=LIFECYCLE_CLEANUP_SECONDS,
    )
    cleanup_attempted = False
    cleanup_errors: list[str] = []
    try:
        returncode = wait_for_job_status(
            job, timeout, deadline, LIFECYCLE_CLEANUP_SECONDS
        )
        with TerminationDeferred():
            cleanup_attempted = True
            record_lifecycle_cleanup(cleanup_errors, job, deadline, returncode is None)
        stdout = job_output(job.stdout_path)
        stderr = job_output(job.stderr_path)
    except BaseException as error:
        with TerminationDeferred():
            if not cleanup_attempted and job.root.exists():
                record_lifecycle_cleanup(cleanup_errors, job, deadline, True)
            retire_job_root(cleanup_errors, job, deadline, "job root removal failed")
            append_cleanup_errors(error, "coalition cleanup error", cleanup_errors)
        raise
    try:
        with TerminationDeferred():
            retire_job_root(cleanup_errors, job, deadline, "job root removal failed")
    except BaseException as error:
        append_cleanup_errors(error, "coalition cleanup error", cleanup_errors)
        raise
    cleanup_error = cleanup_error_text(cleanup_errors)
    if cleanup_error is not None:
        stderr += f"\ncoalition cleanup error: {cleanup_error}\n"
        if returncode == 0:
            raise SimulatorLifecycleError(cleanup_error)
    if returncode is None:
        raise subprocess.TimeoutExpired(command, timeout, stdout, stderr)
    return LifecycleOutcome(command, returncode, stdout, stderr)


def lifecycle_process(
    command: list[str], timeout: float, deadline: float | None
) -> LifecycleOutcome:
    if sys.platform == "darwin":
        # Hosted run 34204502227: preflight launchd containment starves
        # before any simulator work starts. Readiness probes contain
        # nothing of ours, so run them direct; xcodebuild teardown keeps
        # full containment because real children exist there. Fail-closed:
        # any live tracked child forces the contained path, and the
        # forgery/identity checks below are untouched.
        if tracked_children_live():
            return contained_lifecycle_process(command, timeout, deadline)
        return direct_lifecycle_process(command, timeout, deadline)
    return direct_lifecycle_process(command, timeout, deadline)


def cleanup_process_evidence(
    evidence: str, cleanup_error: str | None
) -> str:
    if cleanup_error is None:
        return evidence
    separator = "" if not evidence or evidence.endswith("\n") else "\n"
    return f"{evidence}{separator}containment cleanup error = {cleanup_error}\n"


def lifecycle_command(
    args: argparse.Namespace,
    label: str,
    command: list[str],
    check: bool = True,
    timeout: float | None = None,
) -> LifecycleOutcome:
    command_timeout = lifecycle_timeout(args, label, timeout)
    deadline = getattr(args, "wall_deadline", None)
    try:
        result = lifecycle_process(command, command_timeout, deadline)
    except subprocess.TimeoutExpired as error:
        append_lifecycle_evidence(args, label, command, None, error.stdout, error.stderr)
        raise SimulatorLifecycleError(
            f"{label} timed out after {command_timeout:g}s"
        ) from error
    except DirectHandshakeTimeout as error:
        record_handshake_evidence(args, label, command, error)
        raise
    append_lifecycle_evidence(
        args, label, command, result.returncode, result.stdout, result.stderr
    )
    if check and result.returncode:
        raise SimulatorLifecycleError(f"{label} exited {result.returncode}")
    return result


def record_handshake_evidence(
    args: argparse.Namespace,
    label: str,
    command: list[str],
    error: DirectHandshakeTimeout,
) -> None:
    # Diagnostics only: a failed write must not turn the infrastructure
    # failure into an evidence failure.
    try:
        append_lifecycle_evidence(
            args, label, command, None, "", f"{error}: {error.lifecycle}\n"
        )
    except OSError as write_error:
        append_secondary_error(error, "handshake evidence write failed", write_error)


def diagnostic_command(
    args: argparse.Namespace, label: str, command: list[str]
) -> None:
    timeout = min(getattr(args, "simulator_timeout", 120.0), 20.0)
    try:
        lifecycle_command(args, label, command, check=False, timeout=timeout)
    except SimulatorLifecycleError as error:
        report_stderr_error(error, "classification=simulator-diagnostic-failure; ")


def capture_host_process_diagnostic(args: argparse.Namespace, label: str) -> None:
    timeout = min(getattr(args, "simulator_timeout", 120.0), 20.0)
    try:
        deadline = time.monotonic() + lifecycle_timeout(args, label, timeout)
        output = deadline_call(
            lambda: host_process_census(deadline),
            deadline,
            "host process census deadline expired",
        )
        append_lifecycle_evidence(
            args, label, ["libproc", "stable-process-census"], 0, output, ""
        )
    except SimulatorLifecycleError as error:
        report_stderr_error(error, "classification=simulator-diagnostic-failure; ")


def sleep_with_wall_budget(
    args: argparse.Namespace, duration: float, label: str
) -> None:
    remaining = remaining_wall_budget(args)
    if remaining is not None and remaining < duration + CLEANUP_RESERVE_SECONDS:
        raise SimulatorLifecycleError(f"wall timeout exhausted before {label}")
    time.sleep(duration)


def append_lifecycle_evidence(
    args: argparse.Namespace,
    label: str,
    command: list[str],
    returncode: int | None,
    stdout: str | bytes | None,
    stderr: str | bytes | None,
) -> None:
    def display(value: str | bytes | None) -> str:
        if isinstance(value, bytes):
            return value.decode("utf-8", errors="replace")
        return value or ""

    content = (
        f"## {label}\ncommand={command!r}\nreturncode={returncode}\n"
        f"stdout:\n{display(stdout)}\nstderr:\n{display(stderr)}\n"
    )
    path = args.diagnostics_dir / "simulator-lifecycle.log"
    with path.open("a", encoding="utf-8") as evidence:
        evidence.write(content)


def normalized_version(version: tuple[int, ...]) -> tuple[int, ...]:
    values = list(version)
    while len(values) > 1 and values[-1] == 0:
        values.pop()
    return tuple(values)


def runtime_version(identifier: str) -> tuple[int, ...]:
    match = re.search(r"(?:^|\.)iOS-(\d+(?:-\d+)*)$", identifier)
    if match is None:
        raise SimulatorLifecycleError(f"unsupported simulator runtime {identifier!r}")
    return normalized_version(tuple(int(value) for value in match.group(1).split("-")))


def requested_os_version(value: str | None) -> tuple[int, ...] | None:
    if value is None or value == "latest":
        return None
    if not re.fullmatch(r"\d+(?:\.\d+)*", value):
        raise SimulatorLifecycleError(f"unsupported simulator OS constraint {value!r}")
    return normalized_version(tuple(int(component) for component in value.split(".")))


def simulator_candidates(
    devices: object, destination: SimulatorDestination
) -> list[SimulatorCandidate]:
    if not isinstance(devices, dict):
        raise SimulatorLifecycleError("malformed simulator inventory")
    candidates: list[SimulatorCandidate] = []
    for runtime_identifier, runtime_devices in devices.items():
        if not isinstance(runtime_identifier, str) or not isinstance(runtime_devices, list):
            raise SimulatorLifecycleError("malformed simulator inventory")
        if ".iOS-" not in runtime_identifier:
            continue
        runtime = runtime_version(runtime_identifier)
        for device in runtime_devices:
            if not isinstance(device, dict) or not device.get("isAvailable"):
                continue
            name = device.get("name")
            udid = device.get("udid")
            state = device.get("state")
            if not all(isinstance(value, str) for value in (name, udid, state)):
                raise SimulatorLifecycleError("malformed selected simulator")
            if destination.name is None or name == destination.name:
                candidates.append(SimulatorCandidate(name, udid, state, runtime))
    return candidates


def constrained_candidates(
    candidates: list[SimulatorCandidate], destination: SimulatorDestination
) -> list[SimulatorCandidate]:
    expected_os = requested_os_version(destination.os_version)
    # xcodebuild picks the latest OS only for a name; an id already names one device.
    implicit_latest = destination.os_version is None and destination.udid is None
    if (implicit_latest or destination.os_version == "latest") and candidates:
        expected_os = max(candidate.runtime for candidate in candidates)
    selected = [
        candidate
        for candidate in candidates
        if (destination.udid is None or candidate.udid == destination.udid)
        and (expected_os is None or candidate.runtime == expected_os)
    ]
    return selected


def available_simulator(args: argparse.Namespace) -> tuple[str, str]:
    result = lifecycle_command(
        args,
        "list-available-simulators",
        ["xcrun", "simctl", "list", "devices", "available", "--json"],
    )
    try:
        devices = json.loads(result.stdout)["devices"]
    except (KeyError, TypeError, json.JSONDecodeError) as error:
        raise SimulatorLifecycleError("malformed simulator inventory") from error
    destination = args.simulator_destination
    matches = constrained_candidates(simulator_candidates(devices, destination), destination)
    if not matches:
        raise SimulatorLifecycleError(
            f"no available simulator satisfies destination {destination.raw!r}"
        )
    selected = next(
        (device for device in matches if device.state == "Booted"),
        matches[0],
    )
    return selected.udid, selected.state


def boot_and_check_simulator(
    args: argparse.Namespace, udid: str, state: str
) -> None:
    if state != "Booted":
        lifecycle_command(args, "boot-simulator", ["xcrun", "simctl", "boot", udid])
    lifecycle_command(
        args, "wait-for-simulator-boot", ["xcrun", "simctl", "bootstatus", udid, "-b"]
    )
    lifecycle_command(
        args,
        "check-simulator-springboard",
        [
            "xcrun",
            "simctl",
            "spawn",
            udid,
            "launchctl",
            "print",
            "system/com.apple.SpringBoard",
        ],
    )
    lifecycle_command(
        args, "check-simulator-services", ["xcrun", "simctl", "listapps", udid]
    )


def capture_simulator_diagnostics(
    args: argparse.Namespace, udid: str | None, label: str
) -> None:
    diagnostic_command(
        args, f"{label}-devices", ["xcrun", "simctl", "list", "devices"]
    )
    if udid is not None:
        diagnostic_command(
            args,
            f"{label}-springboard",
            [
                "xcrun",
                "simctl",
                "spawn",
                udid,
                "launchctl",
                "print",
                "system/com.apple.SpringBoard",
            ],
        )
    capture_host_process_diagnostic(args, f"{label}-host-processes")


def recover_simulator(args: argparse.Namespace, udid: str | None, label: str) -> str:
    capture_simulator_diagnostics(args, udid, f"{label}-before-recovery")
    if udid is not None:
        diagnostic_command(
            args,
            "shutdown-simulator",
            ["xcrun", "simctl", "shutdown", udid],
        )
    lifecycle_command(
        args,
        "restart-core-simulator-service",
        ["killall", "-9", "com.apple.CoreSimulator.CoreSimulatorService"],
        check=False,
    )
    sleep_with_wall_budget(args, 2, "CoreSimulator restart delay")
    recovered_udid, recovered_state = available_simulator(args)
    if recovered_state == "Booted":
        lifecycle_command(
            args,
            "shutdown-recovered-simulator",
            ["xcrun", "simctl", "shutdown", recovered_udid],
        )
        recovered_state = "Shutdown"
    boot_and_check_simulator(args, recovered_udid, recovered_state)
    capture_simulator_diagnostics(args, recovered_udid, f"{label}-after-recovery")
    return recovered_udid


def bind_simulator_destination(command: list[str], udid: str) -> list[str]:
    indices = [index for index, value in enumerate(command) if value == "-destination"]
    if len(indices) != 1 or indices[0] + 1 >= len(command):
        raise SimulatorLifecycleError("xcodebuild command needs one -destination value")
    destination = parse_simulator_destination(command[indices[0] + 1])
    if destination is None:
        raise SimulatorLifecycleError("xcodebuild destination is not an iOS Simulator")
    if destination.udid is not None:
        if destination.udid != udid:
            raise SimulatorLifecycleError("selected simulator violates exact id constraint")
        return command.copy()
    bound = command.copy()
    bound_destination = f"platform=iOS Simulator,id={udid}"
    if destination.architecture is not None:
        bound_destination += f",arch={destination.architecture}"
    bound[indices[0] + 1] = bound_destination
    return bound


def command_option(command: list[str], option: str) -> str | None:
    indices = [index for index, value in enumerate(command) if value == option]
    if not indices:
        return None
    if len(indices) != 1 or indices[0] + 1 >= len(command):
        raise SimulatorLifecycleError(f"xcodebuild command needs at most one {option} value")
    return command[indices[0] + 1]


def parse_simulator_destination(value: str) -> SimulatorDestination | None:
    fields: dict[str, str] = {}
    for component in value.split(","):
        key, separator, field_value = component.partition("=")
        if not separator or not key or not field_value or key in fields:
            raise SimulatorLifecycleError("malformed xcodebuild destination")
        fields[key] = field_value
    if fields.get("platform") != "iOS Simulator":
        return None
    unsupported = fields.keys() - SIMULATOR_DESTINATION_KEYS
    if unsupported:
        raise SimulatorLifecycleError(
            f"unsupported iOS Simulator constraints: {sorted(unsupported)!r}"
        )
    if not fields.get("name") and not fields.get("id"):
        raise SimulatorLifecycleError("iOS Simulator destination needs a name or id")
    requested_os_version(fields.get("OS"))
    architecture = fields.get("arch")
    if architecture is not None and architecture not in SIMULATOR_ARCHITECTURES:
        raise SimulatorLifecycleError(
            f"unsupported iOS Simulator architecture {architecture!r}"
        )
    return SimulatorDestination(
        value,
        fields.get("name"),
        fields.get("id"),
        fields.get("OS"),
        architecture,
    )


def simulator_destination_from_command(
    command: list[str], simulator_name: str | None
) -> SimulatorDestination | None:
    raw_destination = command_option(command, "-destination")
    destination = (
        parse_simulator_destination(raw_destination) if raw_destination is not None else None
    )
    if destination is None:
        if simulator_name:
            raise SimulatorLifecycleError(
                "--simulator-name needs an iOS Simulator destination"
            )
        return None
    if simulator_name and destination.name not in (None, simulator_name):
        raise SimulatorLifecycleError("--simulator-name conflicts with destination name")
    return replace(destination, name=simulator_name) if simulator_name else destination


def simulator_name_from_command(command: list[str]) -> str | None:
    destination = simulator_destination_from_command(command, None)
    return None if destination is None else destination.name


def configure_simulator(args: argparse.Namespace) -> None:
    simulator_name = getattr(args, "simulator_name", None)
    destination = simulator_destination_from_command(args.command, simulator_name)
    args.simulator_destination = destination
    args.simulator_name = destination.name if destination is not None else None
    if destination is None:
        return
    if not getattr(args, "result_bundle_path", None):
        result_path = command_option(args.command, "-resultBundlePath")
        args.result_bundle_path = Path(result_path) if result_path else None
    if args.result_bundle_path is None:
        raise SimulatorLifecycleError("simulator tests need -resultBundlePath")


def test_execution_started(output: str) -> bool:
    return any(pattern.search(output) for pattern in TEST_START_MARKERS)


def recoverable_launch_failure(outcome: AttemptOutcome) -> bool:
    if outcome.timeout_reason is None and outcome.returncode == 0:
        return False
    if test_execution_started(outcome.output):
        return False
    return any(marker in outcome.output for marker in LAUNCH_INFRASTRUCTURE_MARKERS)


def write_log_header(
    log: TextIO, attempt: int, evidence_errors: list[OSError]
) -> None:
    try:
        log.write(f"\n=== xcodebuild attempt {attempt} ===\n")
    except OSError as error:
        evidence_errors.append(error)


def append_failed_attempt_cleanup(
    error: BaseException,
    job: LaunchdJob,
    deadline: float | None,
    cleanup_attempted: bool,
    cleanup_errors: list[str],
) -> None:
    # cleanup_errors holds any errors of an attempted cleanup, an interrupted
    # one included, so a root that cleanup kept for its label is never removed
    # here, and a root whose cleanup was cut short goes only after its label.
    with TerminationDeferred():
        if not cleanup_attempted and job.root.exists():
            record_cleanup_failure(
                cleanup_errors,
                "containment cleanup failed",
                lambda: cleanup_contained_job(job, deadline, True),
            )
        retire_job_root(cleanup_errors, job, deadline, "job root removal failed")
        append_cleanup_errors(error, "xcodebuild cleanup error", cleanup_errors)


def finish_attempt_cleanup(
    job: LaunchdJob, deadline: float | None, timed_out: bool, cleanup_errors: list[str]
) -> str | None:
    try:
        cleanup_contained_job(job, deadline, timed_out)
    except SimulatorLifecycleError as error:
        cleanup_errors.append(safe_exception_text(error))
    except BaseException as error:
        # A cleanup cut short may have left the label loaded. Recording that
        # makes the failure path boot the label out before it removes the
        # root, or keep the root.
        cleanup_errors.append(
            f"containment cleanup interrupted: {safe_exception_text(error)}"
        )
        raise
    retire_job_root(cleanup_errors, job, deadline, "job root removal failed")
    return cleanup_error_text(cleanup_errors)


def run_attempt(
    args: argparse.Namespace,
    command: list[str],
    log: TextIO,
    attempt: int,
    run_started: float,
    evidence_errors: list[OSError],
) -> AttemptOutcome:
    write_log_header(log, attempt, evidence_errors)
    remaining = remaining_wall_budget(args)
    required_reserve = CONTAINED_JOB_CLEANUP_SECONDS + TIMEOUT_EVIDENCE_SECONDS
    if remaining is not None and remaining <= required_reserve:
        raise SimulatorLifecycleError("wall timeout exhausted before xcodebuild")
    deadline = getattr(args, "wall_deadline", None)
    setup_deadline = reserved_deadline(deadline, TIMEOUT_EVIDENCE_SECONDS)
    job = spawn_contained_job(
        command, True, setup_deadline, bootstrap_maximum=LIFECYCLE_BOOTSTRAP_SECONDS,
        cleanup_reserve=CONTAINED_JOB_CLEANUP_SECONDS,
    )
    cleanup_attempted = False
    cleanup_errors: list[str] = []
    try:
        returncode, output, timeout_reason = observe_attempt(
            job, args, run_started, log, evidence_errors
        )
        process_evidence = ""
        if timeout_reason:
            evidence_deadline = process_evidence_deadline(deadline)
            process_evidence = launchd_job_evidence(job, evidence_deadline)
        with TerminationDeferred():
            cleanup_attempted = True
            cleanup_error = finish_attempt_cleanup(
                job, deadline, timeout_reason is not None, cleanup_errors
            )
        process_evidence = cleanup_process_evidence(process_evidence, cleanup_error)
        return AttemptOutcome(
            returncode if returncode is not None else -signal.SIGKILL,
            output,
            timeout_reason,
            process_evidence,
            cleanup_error,
        )
    except BaseException as error:
        append_failed_attempt_cleanup(
            error, job, deadline, cleanup_attempted, cleanup_errors
        )
        raise


def timeout_classification(args: argparse.Namespace, outcome: AttemptOutcome) -> tuple[str, int]:
    if tests_completed(outcome.output, args.completion_marker):
        return "post-test-finalization-timeout", POST_TEST_TIMEOUT
    if recoverable_launch_failure(outcome):
        return "pre-test-launch-infrastructure-timeout", PRETEST_INFRASTRUCTURE_FAILURE
    return "test-execution-timeout", TEST_EXECUTION_TIMEOUT


def preserve_partial_result_bundle(args: argparse.Namespace, attempt: int) -> None:
    result_bundle = getattr(args, "result_bundle_path", None)
    if result_bundle is None or not result_bundle.exists():
        return
    preserved = args.diagnostics_dir / f"attempt-{attempt}.xcresult"
    if preserved.exists():
        if preserved.is_dir():
            shutil.rmtree(preserved)
        else:
            preserved.unlink()
    result_bundle.replace(preserved)


def record_timeout(
    args: argparse.Namespace,
    outcome: AttemptOutcome,
    attempt: int,
    run_started: float,
    evidence_errors: list[OSError],
) -> int:
    classification, returncode = timeout_classification(args, outcome)
    assert outcome.timeout_reason is not None
    try:
        write_timeout_evidence(
            args,
            attempt,
            classification,
            outcome.timeout_reason,
            run_started,
            outcome.process_evidence,
        )
    except OSError as error:
        # A lost timeout record is an evidence failure like a lost log line:
        # attempt_exit_code returns 126 for it after the timeout and cleanup
        # classifications are printed.
        evidence_errors.append(error)
    print(f"classification={classification}; {outcome.timeout_reason}", file=sys.stderr)
    return returncode


def attempt_exit_code(
    outcome: AttemptOutcome,
    timeout_code: int | None,
    evidence_errors: list[OSError],
) -> int | None:
    # Every failure of the attempt prints its classification before an exit
    # code is chosen, so none hides another; a timeout has printed its own in
    # record_timeout. The exit code then follows precedence: evidence failure,
    # because no other result can be audited without the log or the timeout
    # record; then the test result or timeout class; then cleanup failure,
    # which only replaces a success. None means the attempt may be retried.
    if outcome.cleanup_error is not None:
        print(
            f"classification=containment-cleanup-failure; {outcome.cleanup_error}",
            file=sys.stderr,
        )
    if evidence_failed(evidence_errors):
        return EVIDENCE_FAILURE
    succeeded = outcome.returncode == 0 and outcome.timeout_reason is None
    if outcome.cleanup_error is not None and succeeded:
        return PRETEST_INFRASTRUCTURE_FAILURE
    if not recoverable_launch_failure(outcome):
        return timeout_code if timeout_code is not None else outcome.returncode
    return None


def prepare_simulator(args: argparse.Namespace) -> tuple[str, bool]:
    udid: str | None = None
    try:
        udid, state = available_simulator(args)
        boot_and_check_simulator(args, udid, state)
        return udid, False
    except SimulatorLifecycleError as error:
        report_stderr_error(error, "classification=simulator-preflight-failure; ")
        return recover_simulator(args, udid, "preflight"), True


def termination_notes(termination: BaseException | None) -> list[str]:
    # A termination raised after deferred cleanup carries the interrupted
    # error as its context, and the cleanup details are notes on that error.
    # Raising never chains a cycle, so the walk ends.
    notes: list[str] = []
    error = termination
    while error is not None:
        try:
            notes.extend(object.__getattribute__(error, "__notes__"))
        except AttributeError:
            pass
        error = error.__context__
    return [note for note in notes if type(note) is str]


def report_termination(signal_number: int, termination: BaseException | None) -> int:
    # The exit code follows the shell convention for death by a signal, so
    # callers read the same status as before the runner cleaned up. A cleanup
    # failure is printed but, as in attempt_exit_code, never replaces it.
    name = signal.Signals(signal_number).name
    try:
        print(f"classification=runner-terminated; signal={name}", file=sys.stderr)
        notes = termination_notes(termination)
        if notes:
            print(
                f"classification=containment-cleanup-failure; {'; '.join(notes)}",
                file=sys.stderr,
            )
    except BaseException:
        # The cleanup already ran; a failed report must not change the exit.
        pass
    return 128 + signal_number


def run_with_sigterm_cleanup(args: argparse.Namespace) -> int:
    # SIGTERM unwinds the test run through the same cleanup as a failed
    # attempt; a repeat is only recorded. A request that a broad handler
    # recorded as an error, instead of letting it unwind, is reported the same
    # way. Once run() returns no job is left, so SIGTERM is then ignored:
    # Python resets its own handlers to the default action at exit, and a
    # late signal would otherwise replace the reported status. Each step stays
    # inside the try, so a first request between them still reaches a report.
    signal.signal(signal.SIGTERM, request_termination)
    try:
        exit_code = run(args)
        requested = TERMINATION.signal_number
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if requested is None:
            return exit_code
    except RunnerTerminated as error:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        return report_termination(error.signal_number, error)
    return report_termination(requested, None)


def run(args: argparse.Namespace) -> int:
    run_started = time.monotonic()
    args.wall_deadline = run_started + args.wall_timeout
    evidence_errors: list[OSError] = []
    recovery_used = False
    command = args.command
    simulator_udid: str | None = None
    try:
        args.log_path.parent.mkdir(parents=True, exist_ok=True)
        args.diagnostics_dir.mkdir(parents=True, exist_ok=True)
        configure_simulator(args)
        if args.simulator_destination is not None:
            simulator_udid, recovery_used = prepare_simulator(args)
            command = bind_simulator_destination(command, simulator_udid)
        with args.log_path.open("w", encoding="utf-8", buffering=1) as log:
            for attempt in (1, 2):
                outcome = run_attempt(
                    args, command, log, attempt, run_started, evidence_errors
                )
                timeout_code = (
                    record_timeout(args, outcome, attempt, run_started, evidence_errors)
                    if outcome.timeout_reason
                    else None
                )
                exit_code = attempt_exit_code(outcome, timeout_code, evidence_errors)
                if exit_code is not None:
                    return exit_code
                if recovery_used or simulator_udid is None:
                    return PRETEST_INFRASTRUCTURE_FAILURE
                preserve_partial_result_bundle(args, attempt)
                simulator_udid = recover_simulator(args, simulator_udid, f"attempt-{attempt}")
                command = bind_simulator_destination(args.command, simulator_udid)
                recovery_used = True
                print("classification=pre-test-launch-infrastructure-retry", file=sys.stderr)
    except OSError as error:
        report_stderr_error(error, "classification=evidence-write-failure; ")
        return EVIDENCE_FAILURE
    except SimulatorLifecycleError as error:
        report_stderr_error(error, "classification=simulator-infrastructure-failure; ")
        return PRETEST_INFRASTRUCTURE_FAILURE
    return PRETEST_INFRASTRUCTURE_FAILURE


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--idle-timeout", type=float, required=True)
    parser.add_argument("--wall-timeout", type=float, required=True)
    parser.add_argument("--log-path", type=Path, required=True)
    parser.add_argument("--diagnostics-dir", type=Path, required=True)
    parser.add_argument("--completion-marker", required=True)
    parser.add_argument("--simulator-name")
    parser.add_argument("--simulator-timeout", type=float, default=120)
    parser.add_argument("--result-bundle-path", type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.command[:1] == ["--"]:
        args.command = args.command[1:]
    if not args.command:
        parser.error("a command is required after --")
    if args.idle_timeout <= 0 or args.wall_timeout <= 0 or args.simulator_timeout <= 0:
        parser.error("timeouts must be positive")
    return args


def run_contained_child(arguments: list[str]) -> int:
    if len(arguments) < 9 or arguments[7] != "--" or arguments[6] not in {"0", "1"}:
        print("invalid contained-child arguments", file=sys.stderr)
        return PRETEST_INFRASTRUCTURE_FAILURE
    return contained_child(
        Path(arguments[1]),
        Path(arguments[2]),
        Path(arguments[3]),
        Path(arguments[4]),
        arguments[5],
        arguments[6] == "1",
        arguments[8:],
    )


def run_direct_child(arguments: list[str]) -> int:
    if len(arguments) < 10 or arguments[8] != "--":
        print("invalid direct-child arguments", file=sys.stderr)
        return PRETEST_INFRASTRUCTURE_FAILURE
    return direct_child(
        int(arguments[1]),
        int(arguments[2]),
        int(arguments[3]),
        arguments[4],
        arguments[5],
        arguments[6],
        int(arguments[7]),
        arguments[9:],
    )


def write_direct_atomic_temporary(
    path: Path, temporary: Path, content: bytes
) -> None:
    write = open_atomic_write(path, temporary)
    primary_error: BaseException | None = None
    try:
        write_atomic_descriptor(write.descriptor, content)
        validate_atomic_temporary_file(write)
    except BaseException as error:
        primary_error = error
        raise
    finally:
        close_atomic_write(write, primary_error)


def run_atomic_writer(arguments: list[str]) -> int:
    if len(arguments) != 3:
        print("invalid atomic-writer arguments", file=sys.stderr)
        return PRETEST_INFRASTRUCTURE_FAILURE
    try:
        path = Path(arguments[1])
        temporary = Path(arguments[2])
        if os.path.normpath(arguments[2]) != arguments[2]:
            raise OSError("invalid atomic temporary path")
        content = sys.stdin.buffer.read()
        write_direct_atomic_temporary(path, temporary, content)
    except (OSError, ValueError) as error:
        report_stderr_error(error)
        return PRETEST_INFRASTRUCTURE_FAILURE
    return 0


def main() -> int:
    if sys.argv[1:2] == [CONTAINED_CHILD_ARGUMENT]:
        return run_contained_child(sys.argv[1:])
    if sys.argv[1:2] == [DIRECT_CHILD_ARGUMENT]:
        return run_direct_child(sys.argv[1:])
    if sys.argv[1:2] == [ATOMIC_WRITER_ARGUMENT]:
        return run_atomic_writer(sys.argv[1:])
    # The child modes above keep the default SIGTERM action, and exec resets
    # the runner's handler in every child.
    return run_with_sigterm_cleanup(parse_args())


if __name__ == "__main__":
    raise SystemExit(main())
