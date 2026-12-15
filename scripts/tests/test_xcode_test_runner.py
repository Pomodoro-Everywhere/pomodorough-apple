from __future__ import annotations

import argparse
from contextlib import AbstractContextManager, contextmanager, redirect_stderr
import ctypes
from dataclasses import replace
import dis
import errno
import gc
import io
import json
import os
from pathlib import Path
import re
import select
import signal
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import uuid
from typing import Callable, Iterator
from unittest import mock

from scripts import run_xcode_tests


ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "scripts" / "run_xcode_tests.py"
WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
SYSTEM_SOCKET_TYPE = socket.socket
SYSTEM_OS_CLOSE = os.close
# The deny-default shape of SwiftPM's manifest profile. Unlike an allow-default
# profile, it cannot be applied inside another sandbox.
PACKAGE_MANIFEST_SANDBOX = (
    '(version 1)(deny default)(import "system.sb")(allow file-read*)(allow process*)'
)
FINALIZER_LOCK_CASE_SOURCE = textwrap.dedent(
    """
    import errno
    import os
    import sys
    from scripts import run_xcode_tests as runner

    descriptor, peer = os.pipe()
    direct = sys.argv[1] == "direct"
    armed = sys.argv[2] == "armed"
    owner = (runner.DirectDescriptorOwner(descriptor) if direct
             else runner.AcquiredDescriptor(descriptor))
    if not armed:
        if direct:
            owner._armed = False
        else:
            assert owner.release() == descriptor
    with runner.DESCRIPTOR_CLOSE_LOCK:
        owner.__del__()
    if armed:
        try:
            os.fstat(descriptor)
        except OSError as error:
            assert error.errno == errno.EBADF
        else:
            raise AssertionError("armed descriptor remained open")
    else:
        os.fstat(descriptor)
        os.close(descriptor)
    owner.__del__()
    os.close(peer)
    """
)


ROUND49_LOCK_CLOSE_CASE_SOURCE = textwrap.dedent(
    """
    import errno
    import os
    import sys
    from scripts import run_xcode_tests as runner

    descriptor, peer = os.pipe()
    direct = sys.argv[1] == "direct"
    armed = sys.argv[2] == "armed"
    owner = (runner.DirectDescriptorOwner(descriptor) if direct
             else runner.AcquiredDescriptor(descriptor))
    if not armed:
        if direct:
            owner._armed = False
        else:
            assert owner.release() == descriptor
    with runner.DESCRIPTOR_CLOSE_LOCK:
        owner.close()
    if armed:
        try:
            os.fstat(descriptor)
        except OSError as error:
            assert error.errno == errno.EBADF
        else:
            raise AssertionError("armed descriptor remained open")
    else:
        os.fstat(descriptor)
        os.close(descriptor)
    owner.close()
    os.close(peer)
    """
)


def reuse_descriptor_number(descriptor: int) -> None:
    replacement = os.open(os.devnull, os.O_RDONLY)
    if replacement == descriptor:
        return
    os.dup2(replacement, descriptor)
    SYSTEM_OS_CLOSE(replacement)


def close_test_descriptor(descriptor: int) -> None:
    try:
        SYSTEM_OS_CLOSE(descriptor)
    except OSError:
        pass


class DirectSpawnCleanupSignal(BaseException):
    pass


class HostileCleanupSignal(BaseException):
    def __init__(self, detail: str) -> None:
        BaseException.__init__(self, detail)
        self.string_calls = 0
        self.representation_calls = 0
        self.argument_reads = 0

    @property
    def args(self) -> tuple[object, ...]:
        self.argument_reads += 1
        raise RuntimeError("hostile args property")

    @args.setter
    def args(self, _value: object) -> None:
        raise RuntimeError("hostile args setter")

    def __str__(self) -> str:
        self.string_calls += 1
        raise RuntimeError("hostile string formatter")

    def __repr__(self) -> str:
        self.representation_calls += 1
        raise RuntimeError("hostile representation formatter")


class HostileFormattingError(OSError):
    def __init__(self, detail: str) -> None:
        BaseException.__init__(self, detail)
        self.string_calls = 0
        self.representation_calls = 0
        self.argument_reads = 0
        self.format_calls = 0

    @property
    def args(self) -> tuple[object, ...]:
        self.argument_reads += 1
        raise RuntimeError("hostile args property")

    @args.setter
    def args(self, _value: object) -> None:
        raise RuntimeError("hostile args setter")

    def __str__(self) -> str:
        self.string_calls += 1
        raise RuntimeError("hostile string formatter")

    def __repr__(self) -> str:
        self.representation_calls += 1
        raise RuntimeError("hostile representation formatter")

    def __format__(self, _specification: str) -> str:
        self.format_calls += 1
        raise RuntimeError("hostile format protocol")


class HostileDirectSocket:
    def __init__(self, primary: BaseException, cleanup: BaseException) -> None:
        self.primary = primary
        self.cleanup = cleanup
        self.close_calls = 0

    def bind(self, _path: str) -> None:
        raise self.primary

    def connect(self, _path: str) -> None:
        raise self.primary

    def close(self) -> None:
        self.close_calls += 1
        raise self.cleanup


class HostileDetachSocket(socket.socket):
    def accept(self) -> tuple[socket.socket, object]:
        descriptor, address = self._accept()
        return SYSTEM_SOCKET_TYPE(fileno=descriptor), address

    def detach(self) -> int:
        raise HostileCleanupSignal("borrowed descriptor detach interrupted")


class InterruptingDescriptorSet(set[int]):
    def __init__(self, values: set[int]) -> None:
        super().__init__(values)
        self.remove_calls = 0

    def remove(self, descriptor: int) -> None:
        super().remove(descriptor)
        self.remove_calls += 1
        if self.remove_calls == 1:
            raise KeyboardInterrupt("descriptor transfer interrupted")


class PublishingThenInterruptingDescriptorSet(set[int]):
    def __init__(self, primary: BaseException) -> None:
        super().__init__()
        self.primary = primary
        self.add_calls = 0

    def add(self, descriptor: int) -> None:
        super().add(descriptor)
        self.add_calls += 1
        if self.add_calls == 1:
            raise self.primary


class PartiallyRestoringDescriptorSet(set[int]):
    def __init__(
        self,
        values: set[int],
        primary: BaseException,
        restore_errors: tuple[BaseException, BaseException],
    ) -> None:
        super().__init__(values)
        self.primary = primary
        self.restore_errors = restore_errors
        self.remove_calls = 0
        self.add_calls = 0

    def remove(self, descriptor: int) -> None:
        super().remove(descriptor)
        self.remove_calls += 1
        if self.remove_calls == 2:
            raise self.primary

    def add(self, descriptor: int) -> None:
        self.add_calls += 1
        if self.add_calls == 1:
            super().add(descriptor)
            raise self.restore_errors[0]
        if self.add_calls == 2:
            raise self.restore_errors[1]
        super().add(descriptor)


def interrupt_with_base_exception_at_opcode(
    function: Callable[..., object],
    offset: int,
    operation: Callable[[], object],
    primary: BaseException,
) -> BaseException:
    code, previous = function.__code__, sys.gettrace()

    def trace(frame: object, event: str, _argument: object) -> object:
        if frame.f_code is code:
            frame.f_trace_opcodes = True
            if event == "opcode" and frame.f_lasti == offset:
                raise primary
        return trace

    sys.settrace(trace)
    try:
        operation()
    except BaseException as error:
        if error is not primary:
            raise AssertionError("interrupt identity changed") from error
    else:
        raise AssertionError(f"opcode {offset} was not interrupted")
    finally:
        sys.settrace(previous)
    return primary


def interrupt_worker_with_base_exception_at_opcode(
    function: Callable[..., object],
    offset: int,
    operation: Callable[[], object],
    primary: BaseException,
    occurrence: int = 1,
) -> BaseException:
    code, previous = function.__code__, threading.gettrace()
    reached = threading.Event()
    hits = 0

    def trace(frame: object, event: str, _argument: object) -> object:
        nonlocal hits
        if frame.f_code is code:
            frame.f_trace_opcodes = True
            if event == "opcode" and frame.f_lasti == offset:
                hits += 1
                if hits == occurrence:
                    reached.set()
                    raise primary
        return trace

    threading.settrace(trace)
    try:
        operation()
    except BaseException as error:
        if error is not primary:
            raise AssertionError("worker interrupt identity changed") from error
    else:
        raise AssertionError(f"worker opcode {offset} was not interrupted")
    finally:
        threading.settrace(previous)
    if not reached.is_set():
        raise AssertionError(f"worker opcode {offset} was not reached")
    return primary


def swallow_worker_base_exception_at_opcode(
    function: Callable[..., object],
    offset: int,
    operation: Callable[[], object],
    primary: BaseException,
) -> None:
    code, previous = function.__code__, threading.gettrace()
    reached = threading.Event()

    def trace(frame: object, event: str, _argument: object) -> object:
        if frame.f_code is code:
            frame.f_trace_opcodes = True
            if event == "opcode" and frame.f_lasti == offset:
                reached.set()
                raise primary
        return trace

    threading.settrace(trace)
    try:
        operation()
    finally:
        threading.settrace(previous)
    if not reached.is_set():
        raise AssertionError(f"worker opcode {offset} was not reached")


def swallow_current_base_exception_at_opcode(
    function: Callable[..., object],
    offset: int,
    operation: Callable[[], object],
    primary: BaseException,
) -> None:
    code, previous = function.__code__, sys.gettrace()
    reached = False

    def trace(frame: object, event: str, _argument: object) -> object:
        nonlocal reached
        if frame.f_code is code:
            frame.f_trace_opcodes = True
            if event == "opcode" and frame.f_lasti == offset:
                reached = True
                raise primary
        return trace

    sys.settrace(trace)
    try:
        operation()
    finally:
        sys.settrace(previous)
    if not reached:
        raise AssertionError(f"current opcode {offset} was not reached")


def interrupt_at_opcode(
    function: Callable[..., object],
    offset: int,
    operation: Callable[[], object],
    detail: str,
) -> KeyboardInterrupt:
    primary = KeyboardInterrupt(detail)
    interrupt_with_base_exception_at_opcode(function, offset, operation, primary)
    return primary


def unique_opcode_offset(
    function: Callable[..., object], opname: str, argval: object = None
) -> int:
    offsets = [
        instruction.offset
        for instruction in dis.get_instructions(function)
        if instruction.opname == opname
        and (argval is None or instruction.argval == argval)
    ]
    if len(offsets) != 1:
        raise AssertionError((function.__name__, opname, argval, offsets))
    return offsets[0]


def opcode_after_named_call(function: Callable[..., object], name: str) -> int:
    instructions = list(dis.get_instructions(function))
    load_index = next(
        index
        for index, instruction in enumerate(instructions)
        if instruction.opname in {"LOAD_ATTR", "LOAD_METHOD"}
        and instruction.argval == name
    )
    store_index = next(
        index
        for index in range(load_index + 1, len(instructions))
        if instructions[index].opname.startswith("STORE_")
    )
    call_index = max(
        index
        for index in range(load_index + 1, store_index)
        if instructions[index].opname == "CALL"
    )
    return instructions[call_index + 1].offset


def opcode_after_store(function: Callable[..., object], name: str) -> int:
    instructions = list(dis.get_instructions(function))
    store_index = next(
        index
        for index, instruction in enumerate(instructions)
        if instruction.opname.startswith("STORE_") and instruction.argval == name
    )
    return instructions[store_index + 1].offset


def live_descriptor_numbers() -> set[int]:
    descriptors: set[int] = set()
    for name in os.listdir("/dev/fd"):
        if not name.isdigit():
            continue
        descriptor = int(name)
        try:
            os.fstat(descriptor)
        except OSError:
            continue
        descriptors.add(descriptor)
    return descriptors


def recorded_descriptor_acquisition(
    acquisition: Callable[..., run_xcode_tests.AcquiredDescriptor],
    captured: list[int],
) -> Callable[..., run_xcode_tests.AcquiredDescriptor]:
    def record(*arguments: object, **options: object) -> run_xcode_tests.AcquiredDescriptor:
        owner = acquisition(*arguments, **options)
        captured.append(owner.fileno())
        return owner

    return record


def recorded_pipe_acquisition(
    acquisition: Callable[
        [], tuple[run_xcode_tests.AcquiredDescriptor, run_xcode_tests.AcquiredDescriptor]
    ],
    captured: list[int],
) -> Callable[
    [], tuple[run_xcode_tests.AcquiredDescriptor, run_xcode_tests.AcquiredDescriptor]
]:
    def record() -> tuple[
        run_xcode_tests.AcquiredDescriptor, run_xcode_tests.AcquiredDescriptor
    ]:
        owners = acquisition()
        captured.extend(owner.fileno() for owner in owners)
        return owners

    return record


def assert_repeated_worker_boundary_closes(
    test: unittest.TestCase,
    function: Callable[..., object],
    offset: int,
    operation_factory: Callable[[], tuple[Callable[[], object], Callable[[], None]]],
    occurrence: int = 1,
    repetitions: int = 25,
) -> None:
    for repetition in range(repetitions):
        operation, cleanup = operation_factory()
        before = live_descriptor_numbers()
        primary = DirectSpawnCleanupSignal(f"worker boundary {repetition}")
        try:
            interrupt_worker_with_base_exception_at_opcode(
                function, offset, operation, primary, occurrence
            )
            primary.__traceback__ = None
            gc.collect()
            after = live_descriptor_numbers()
            leaked = after - before
            closed = before - after
            for descriptor in leaked:
                os.close(descriptor)
            test.assertEqual(leaked, set(), f"leaked at repetition {repetition}")
            test.assertEqual(closed, set(), f"closed input at repetition {repetition}")
        finally:
            cleanup()


def interrupt_before_attribute_store(
    function: Callable[..., object],
    attribute: str,
    operation: Callable[[], object],
) -> KeyboardInterrupt:
    offsets = [
        instruction.offset
        for instruction in dis.get_instructions(function)
        if instruction.opname == "STORE_ATTR" and instruction.argval == attribute
    ]
    if len(offsets) != 1:
        raise AssertionError((attribute, offsets))
    return interrupt_at_opcode(
        function, offsets[0], operation, f"interrupted before {attribute}"
    )


def traced_opcode_offsets(
    function: Callable[..., object], operation: Callable[[], object]
) -> tuple[list[int], object]:
    offsets: list[int] = []
    code, previous = function.__code__, sys.gettrace()

    def trace(frame: object, event: str, _argument: object) -> object:
        if frame.f_code is code:
            frame.f_trace_opcodes = True
            if event == "opcode":
                offsets.append(frame.f_lasti)
        return trace

    sys.settrace(trace)
    try:
        outcome = operation()
    finally:
        sys.settrace(previous)
    return list(dict.fromkeys(offsets)), outcome


def exception_evidence(error: BaseException) -> str:
    arguments = BaseException.args.__get__(error, BaseException)
    try:
        notes = object.__getattribute__(error, "__notes__")
    except AttributeError:
        notes = ()
    values = [value for value in (*arguments, *notes) if type(value) is str]
    return "; ".join(values)


def simulator_args(root: Path) -> argparse.Namespace:
    return argparse.Namespace(
        log_path=root / "xcodebuild.log",
        diagnostics_dir=root / "diagnostics",
        command=[
            "xcodebuild",
            "-destination",
            "platform=iOS Simulator,name=iPhone 17",
            "test-without-building",
        ],
        idle_timeout=300,
        wall_timeout=1800,
        completion_marker="Test Suite 'PomodoroughUITests.xctest' passed",
        simulator_name="iPhone 17",
        simulator_timeout=120,
        result_bundle_path=root / "Pomodorough-iOS.xcresult",
    )


def silent_handshake_failure(
    args: argparse.Namespace,
    wrapper: subprocess.Popen[bytes],
    at_deadline: Callable[[], None] = lambda: None,
) -> BaseException:
    """Run a lifecycle command whose wrapper never sends its identity.

    at_deadline runs in the last poll interval, after the handshake loop's
    final liveness check.
    """
    channel = run_xcode_tests.DirectChannel(-1, b"key", peer_identity_required=True)
    channel.buffer = b'{"seq'
    clock = [50.0]

    def advance(_seconds: float) -> None:
        clock[0] += 5.0
        if clock[0] >= 50.0 + run_xcode_tests.DIRECT_WRAPPER_HANDSHAKE_SECONDS:
            at_deadline()

    with mock.patch.object(
        run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
    ), mock.patch.object(run_xcode_tests.time, "sleep", side_effect=advance), mock.patch.object(
        run_xcode_tests, "pump_direct_channel"
    ), mock.patch.object(
        run_xcode_tests,
        "lifecycle_process",
        side_effect=lambda *_arguments: run_xcode_tests.await_direct_identity(
            channel, wrapper, None
        ),
    ):
        try:
            run_xcode_tests.lifecycle_command(
                args, "wait-for-simulator-boot", ["xcrun", "simctl", "bootstatus", "-b"]
            )
        except run_xcode_tests.SimulatorLifecycleError as error:
            return error
    raise AssertionError("silent wrapper handshake did not time out")


def recorded_handshake_failure(
    wrapper: subprocess.Popen[bytes],
    at_deadline: Callable[[], None] = lambda: None,
) -> tuple[BaseException, str]:
    with tempfile.TemporaryDirectory() as directory:
        args = simulator_args(Path(directory))
        args.diagnostics_dir.mkdir()
        error = silent_handshake_failure(args, wrapper, at_deadline)
        return error, (args.diagnostics_dir / "simulator-lifecycle.log").read_text()


def launchd_job(
    root: Path, coalition_id: int | None = 77
) -> run_xcode_tests.LaunchdJob:
    label = "com.pomodorough.xcode-tests.unit"
    return run_xcode_tests.LaunchdJob(
        label,
        f"gui/{os.getuid()}/{label}",
        root,
        root / "stdout.log",
        root / "stderr.log",
        root / "status.json",
        root / "identity.json",
        root / "coalition.json",
        root / "acknowledgement.json",
        coalition_id,
    )


LABEL_BOOTOUT_TIMEOUT = "timeout"
LABEL_ABSENT = subprocess.CompletedProcess(
    [], 3, "", "Boot-out failed: 3: No such process\n"
)


class StarvedLaunchctl:
    """launchctl stand-in for a starved launchd on a mocked clock.

    Bootstrap succeeds. A bootout by plist answers ``plist_bootout`` when it
    is set. A bootout by label answers ``label_bootouts`` in order, then times
    out. Every other call runs out its command maximum and times out. Each
    label call records its start, retry deadline and command maximum.
    """

    def __init__(
        self,
        plist_bootout: subprocess.CompletedProcess[str] | None = None,
        label_bootouts: tuple[object, ...] = (),
    ) -> None:
        self.clock = 100.0
        self.plist_bootout = plist_bootout
        self.label_bootouts = list(label_bootouts)
        self.label_calls: list[tuple[float, float | None]] = []
        self.label_maximums: list[float] = []

    def sleep(self, seconds: float) -> None:
        self.clock += seconds

    def run(
        self,
        arguments: list[str],
        _deadline: float | None,
        maximum: float = 2.0,
        process_cleanup_deadline: float | None = None,
    ) -> subprocess.CompletedProcess[str]:
        verb = arguments[0]
        if verb == "bootstrap":
            return subprocess.CompletedProcess(arguments, 0, "", "")
        if verb == "bootout" and len(arguments) == 3 and self.plist_bootout is not None:
            return self.plist_bootout
        answer: object = LABEL_BOOTOUT_TIMEOUT
        if verb == "bootout" and len(arguments) == 2:
            self.label_calls.append((self.clock, process_cleanup_deadline))
            self.label_maximums.append(maximum)
            if self.label_bootouts:
                answer = self.label_bootouts.pop(0)
        if isinstance(answer, subprocess.CompletedProcess):
            return answer
        self.clock += maximum
        raise run_xcode_tests.SimulatorLifecycleError(
            "launchctl timed out"
        ) from subprocess.TimeoutExpired(arguments, maximum)


def coalition_identity(pid: int, version: int) -> run_xcode_tests.ProcessIdentity:
    token = (0, 0, 0, 0, 0, pid, 0, version)
    return run_xcode_tests.ProcessIdentity(pid, (pid * 10, version), token)


class RefusingLibproc:
    """libproc stand-in whose audit-token signal refuses chosen pids.

    The refusing members are owned by root, the others by uid 501, as in a
    coalition that holds a process whose credentials the runner cannot match.
    """

    def __init__(self, refusals: dict[int, int]) -> None:
        self.refusals = refusals
        self.delivered: list[tuple[int, int]] = []
        self.exited: set[int] = set()

    def proc_signal_with_audittoken(self, token: object, requested: int) -> int:
        pid = int(getattr(token, "_obj").values[5])
        error = self.refusals.get(pid, 0)
        if error == 0:
            self.delivered.append((pid, requested))
        if error == 0 and requested == signal.SIGKILL:
            self.exited.add(pid)
        return error

    def proc_pidpath(self, pid: int, buffer: object, _size: int) -> int:
        path = f"/fake/bin/member-{pid}".encode()
        setattr(buffer, "value", path)
        return len(path)

    def proc_pidinfo(
        self, pid: int, flavor: int, _arg: int, info: object, size: int
    ) -> int:
        if flavor != 13:
            return 0
        record = getattr(info, "_obj")
        owner = 0 if pid in self.refusals else 501
        record.pbsi_uid = record.pbsi_ruid = record.pbsi_svuid = owner
        return size


def refusing_coalition(libproc: RefusingLibproc) -> AbstractContextManager[object]:
    """Patch a coalition whose newest member refuses signals before xcodebuild.

    Members leave the census once they exit, so the drain sees xcodebuild go
    after SIGKILL while the refusing member stays.
    """
    members = [coalition_identity(3333, 43), coalition_identity(2222, 41)]

    def census(
        _coalition_id: int, _deadline: float | None = None
    ) -> list[run_xcode_tests.ProcessIdentity]:
        return [member for member in members if member.pid not in libproc.exited]

    def member_identity(
        pid: int, coalition_id: int, deadline: float | None = None
    ) -> run_xcode_tests.ProcessIdentity | None:
        current = census(coalition_id, deadline)
        return next((member for member in current if member.pid == pid), None)

    return mock.patch.multiple(
        run_xcode_tests,
        LIBPROC=libproc,
        coalition_members=census,
        coalition_member_identity=member_identity,
    )


def forbid_coalition_census() -> AbstractContextManager[object]:
    """Fail any coalition census taken after a clean drain.

    Callers freeze the clock, so an unmocked census of the host's real
    coalition would never reach its deadline and would spin instead of failing.
    """
    return mock.patch.object(
        run_xcode_tests,
        "coalition_members",
        side_effect=AssertionError("coalition census after a clean drain"),
    )


def refusal_detail(pid: int, requested: signal.Signals) -> str:
    return (
        f"pid {pid} '/fake/bin/member-{pid}' uid 0 ruid 0 svuid 0 "
        f"refused {requested.name} with EPERM"
    )


def authenticating_bootout_spawn(clock: list[float]) -> Callable[..., object]:
    """Fake a direct bootout wrapper that authenticates at its cleanup point."""
    direct_job = mock.Mock()

    def spawn(*arguments: object, **options: object) -> object:
        deadline = arguments[1]
        cleanup_reserve = arguments[2]
        if not isinstance(deadline, float) or not isinstance(cleanup_reserve, float):
            raise AssertionError("invalid direct wrapper deadline")
        clock[0] = max(clock[0], deadline - cleanup_reserve)
        callback = options.get("authenticated")
        if not callable(callback):
            raise AssertionError("missing direct authentication callback")
        callback()
        return direct_job

    return spawn


def recording_failure(
    events: list[str], phase: str, detail: str
) -> Callable[..., None]:
    def operation(*_args: object) -> None:
        events.append(phase)
        raise run_xcode_tests.SimulatorLifecycleError(detail)

    return operation


def signaller_text() -> str:
    return f"signaller uid {os.getuid()} euid {os.geteuid()}"


def direct_job(root: Path, marker: str | None = None) -> run_xcode_tests.DirectJob:
    process = mock.Mock(spec=subprocess.Popen)
    process.poll.return_value = None
    return run_xcode_tests.DirectJob(
        root,
        root / "stdout.log",
        root / "stderr.log",
        process,
        run_xcode_tests.ProcessIdentity(123, (456, 789)),
        run_xcode_tests.DirectChannel(-1, b"test-key"),
        marker=marker,
    )


def live_tracked_child(test: unittest.TestCase) -> mock.Mock:
    process = mock.Mock(spec=subprocess.Popen)
    process.poll.return_value = None
    run_xcode_tests.track_direct_child(process)
    test.addCleanup(run_xcode_tests.untrack_direct_child, process)
    return process


def authenticated_direct_spawn(
    job: run_xcode_tests.DirectJob,
) -> Callable[..., run_xcode_tests.DirectJob]:
    def spawn(*_arguments: object, **options: object) -> run_xcode_tests.DirectJob:
        callback = options.get("authenticated")
        if not callable(callback):
            raise AssertionError("missing direct authentication callback")
        callback()
        return job

    return spawn


def lifecycle_test_deadline() -> float:
    return (
        time.monotonic()
        + run_xcode_tests.LAUNCHCTL_AUTHENTICATION_SECONDS
        + run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS
        + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        + run_xcode_tests.CONTAINMENT_HANDSHAKE_SECONDS
        + run_xcode_tests.LIFECYCLE_CLEANUP_SECONDS
    )


def launchctl_test_deadline(command_window: float = 1.0) -> float:
    return (
        time.monotonic()
        + command_window
        + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
    )


# R54-APB01: an orphaned or released direct wrapper must exit well inside
# this bound; HEAD kept polling until its target finished (here 60 s).
DIRECT_RELEASE_SECONDS = 5.0
# A wrapper that stops waiting exits within milliseconds of its error report;
# the held wrapper waits indefinitely, so this window only bounds detection.
FAILED_WRAPPER_HOLD_SECONDS = 0.5
READY_SLEEP_TARGET = [
    sys.executable,
    "-c",
    "import time; print('READY', flush=True); time.sleep(60)",
]
# The target starts a sleeper in its own session, outside the target's group.
DESCENDANT_SLEEP_TARGET = [
    sys.executable,
    "-c",
    textwrap.dedent(
        """
        import subprocess, sys, time
        sleeper = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"],
            start_new_session=True,
        )
        print("READY", sleeper.pid, flush=True)
        time.sleep(60)
        """
    ),
]
# R54-APB11: the target writes its pid to argv[1] and starts an intermediary,
# which starts a sleeper in its own session and writes the sleeper's pid to
# argv[2]. Every interpreter runs with -I -S and imports only os, sys and time:
# full-site starts compiled pathlib and subprocess on hosts whose standard
# library has no bytecode cache, and spent the command budget under load.
DETACHED_TREE_INTERMEDIARY = textwrap.dedent(
    """
    import os, sys
    null = [(os.POSIX_SPAWN_OPEN, fd, os.devnull, os.O_WRONLY, 0) for fd in (1, 2)]
    child = os.posix_spawn(
        sys.executable,
        [sys.executable, "-I", "-S", "-c", "import time; time.sleep(30)"],
        os.environ,
        file_actions=null,
        setsid=True,
    )
    descriptor = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL)
    os.write(descriptor, str(child).encode())
    """
)
DETACHED_TREE_TARGET = textwrap.dedent(
    f"""
    import os, sys, time
    descriptor = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL)
    os.write(descriptor, str(os.getpid()).encode())
    child = os.posix_spawn(
        sys.executable,
        [sys.executable, "-I", "-S", "-c", {DETACHED_TREE_INTERMEDIARY!r}, sys.argv[2]],
        os.environ,
    )
    if os.waitstatus_to_exitcode(os.waitpid(child, 0)[1]) != 0:
        sys.exit(1)
    time.sleep(30)
    """
)
# Runs as the wrapper's parent. It reports the job only once the wrapper has
# reported the sleeper, then waits to be killed.
DIRECT_ORPHAN_PARENT_SOURCE = """
    import json, sys, time
    sys.path.insert(0, sys.argv[1])
    from scripts import run_xcode_tests as runner
    deadline = time.monotonic() + 10
    job = runner.spawn_direct_job(sys.argv[2:], deadline)

    def reported_sleeper():
        try:
            words = job.stdout_path.read_text(encoding="utf-8").split()
        except FileNotFoundError:
            return None
        if len(words) < 2 or words[0] != "READY":
            return None
        current = runner.direct_process_identity(int(words[1]))
        reported = job.channel.descendants
        if current is None or not any(runner.same_direct_process(current, item) for item in reported):
            return None
        return current

    sleeper = None
    while time.monotonic() < deadline:
        runner.pump_direct_channel(job.channel, deadline)
        sleeper = reported_sleeper()
        if job.channel.target is not None and sleeper is not None:
            break
        time.sleep(0.01)
    launched = {
        "root": str(job.root),
        "wrapper": job.process.pid,
        "target": job.channel.target.pid if job.channel.target is not None else -1,
        "sleeper": sleeper.pid if sleeper is not None else -1,
    }
    print(json.dumps(launched), flush=True)
    time.sleep(60)
"""


def direct_identity_is_live(identity: run_xcode_tests.ProcessIdentity) -> bool:
    # Framework Python re-execs at startup and every exec bumps the audit
    # token, so liveness compares pid and start time like the runner does.
    current = run_xcode_tests.direct_process_identity(identity.pid)
    return current is not None and run_xcode_tests.same_direct_process(current, identity)


def wait_for_identity_exit(
    identity: run_xcode_tests.ProcessIdentity, seconds: float
) -> bool:
    deadline = time.monotonic() + seconds
    while direct_identity_is_live(identity):
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.01)
    return True


def kill_live_identity(identity: run_xcode_tests.ProcessIdentity | None) -> None:
    if identity is not None and direct_identity_is_live(identity):
        run_xcode_tests.signal_direct_identity(
            identity, signal.SIGKILL, time.monotonic() + DIRECT_RELEASE_SECONDS
        )


def read_json_line(stream: io.BufferedReader, seconds: float) -> dict[str, object]:
    ready, _, _ = select.select([stream], [], [], seconds)
    if not ready:
        raise AssertionError("helper process printed nothing")
    line = stream.readline()
    if not line:
        raise AssertionError("helper process exited before printing")
    payload = json.loads(line)
    assert isinstance(payload, dict)
    return payload


def await_ready_direct_target(
    job: run_xcode_tests.DirectJob, deadline: float
) -> run_xcode_tests.ProcessIdentity:
    # Darwin targets start only after the parent pumps their handshake.
    while time.monotonic() < deadline:
        run_xcode_tests.pump_direct_channel(job.channel, deadline)
        if job.channel.target is not None and "READY" in job_stdout(job):
            break
        time.sleep(0.01)
    if job.channel.target is None or "READY" not in job_stdout(job):
        raise AssertionError("direct target did not become ready")
    identity = run_xcode_tests.direct_process_identity(job.channel.target.pid)
    if identity is None:
        raise AssertionError("direct target exited before the test released it")
    return identity


def job_stdout(job: run_xcode_tests.DirectJob) -> str:
    try:
        return job.stdout_path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return ""


def reap_direct_job_leftovers(
    job: run_xcode_tests.DirectJob,
    target: run_xcode_tests.ProcessIdentity | None,
) -> None:
    if job.process.poll() is None:
        job.process.kill()
    job.process.wait(timeout=DIRECT_RELEASE_SECONDS)
    run_xcode_tests.untrack_direct_child(job.process)
    kill_live_identity(target)
    run_xcode_tests.close_direct_channel(job.channel)
    shutil.rmtree(job.root, ignore_errors=True)


def reap_tracked_direct_wrappers() -> list[int]:
    # R54-APB01: a real wrapper that a failed test left tracked is killed and
    # reaped here instead of outliving the suite. Mocks stand in for Popen in
    # most tests, so only real processes are touched.
    with run_xcode_tests._TRACKED_CHILDREN_LOCK:
        tracked = list(run_xcode_tests._TRACKED_DIRECT_CHILDREN.values())
    live: list[int] = []
    for process in tracked:
        if type(process) is not subprocess.Popen:
            continue
        if process.poll() is None:
            live.append(process.pid)
            process.kill()
            process.wait(timeout=DIRECT_RELEASE_SECONDS)
        run_xcode_tests.untrack_direct_child(process)
    return live


def live_parent_link(test: unittest.TestCase) -> run_xcode_tests.DirectParentLink:
    runner_end, wrapper_end = socket.socketpair()
    test.addCleanup(runner_end.close)
    test.addCleanup(wrapper_end.close)
    return run_xcode_tests.DirectParentLink(os.getppid(), wrapper_end.fileno())


def start_bare_direct_wrapper(
    root: Path,
) -> tuple[subprocess.Popen[bytes], dict[str, int]]:
    event_read, event_write = os.pipe()
    key_read, key_write = os.pipe()
    acknowledgement_read, acknowledgement_write = os.pipe()
    arguments = run_xcode_tests.direct_child_arguments(
        [sys.executable, "-c", "pass"],
        event_write,
        key_read,
        acknowledgement_read,
        root / "w.sock",
        root / "tp.sock",
        root / "tw.sock",
    )
    inherited = (event_write, key_read, acknowledgement_read)
    try:
        wrapper = subprocess.Popen(
            arguments,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            pass_fds=inherited,
        )
    finally:
        for descriptor in inherited:
            os.close(descriptor)
    parent_ends = {
        "event": event_read,
        "key": key_write,
        "acknowledgement": acknowledgement_write,
    }
    return wrapper, parent_ends


def stop_bare_direct_wrapper(
    wrapper: subprocess.Popen[bytes], parent_ends: dict[str, int]
) -> None:
    if wrapper.poll() is None:
        wrapper.kill()
    wrapper.wait(timeout=DIRECT_RELEASE_SECONDS)
    for descriptor in parent_ends.values():
        os.close(descriptor)


def await_pipe_content(descriptor: int, expected: bytes, seconds: float) -> bool:
    deadline = time.monotonic() + seconds
    content = b""
    while expected not in content:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        ready, _, _ = select.select([descriptor], [], [], remaining)
        if ready:
            chunk = os.read(descriptor, 64 * 1024)
            if not chunk:
                return False
            content += chunk
    return True


def explicit_atomic_temporary(path: Path, token: str = "0123456789abcdef") -> Path:
    return path.with_suffix(f".{token}.tmp")


def invoke_atomic_writer(
    target: Path, temporary: Path | None, content: bytes = b"acknowledgement"
) -> tuple[int, str]:
    stdin = mock.Mock()
    stdin.buffer.read.return_value = content
    stderr = io.StringIO()
    arguments = [run_xcode_tests.ATOMIC_WRITER_ARGUMENT, str(target)]
    if temporary is not None:
        arguments.append(str(temporary))
    with mock.patch.object(
        run_xcode_tests.sys, "stdin", stdin
    ), mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
        result = run_xcode_tests.run_atomic_writer(arguments)
    return result, stderr.getvalue()


# R54-APB06: a slow evidence writer, slower than the old 0.25 s budget and half
# of the current one, must still write both timeout records, so each record
# needs its own budget. The writer is simulated: a real writer child's start on
# a loaded host decided the result before, not the runner's budgets.
SLOW_EVIDENCE_WRITER_SECONDS = 0.5


def slow_evidence_writer_popen(
    granted: list[float],
) -> Callable[..., subprocess.Popen[bytes]]:
    def spawn(command: list[str], **options: object) -> subprocess.Popen[bytes]:
        process = mock.Mock()
        process.args = command
        process.returncode = None
        process.poll.return_value = None

        def communicate(content: bytes, timeout: float) -> tuple[bytes, bytes]:
            # Like a real writer, one given less time than it needs is cut off
            # at the runner's timeout and leaves no record.
            granted.append(timeout)
            if timeout < SLOW_EVIDENCE_WRITER_SECONDS:
                time.sleep(max(timeout, 0))
                process.returncode = process.poll.return_value = -signal.SIGKILL
                raise subprocess.TimeoutExpired(command, timeout)
            time.sleep(SLOW_EVIDENCE_WRITER_SECONDS)
            Path(command[-1]).write_bytes(content)
            process.returncode = process.poll.return_value = 0
            return b"", b""

        process.communicate.side_effect = communicate
        return process

    return spawn


def late_atomic_commit_popen(
    release: threading.Event,
    finished: threading.Event,
    commit_errors: list[OSError],
    threads: list[threading.Thread],
) -> Callable[..., subprocess.Popen[bytes]]:
    def spawn(command: list[str], **options: object) -> subprocess.Popen[bytes]:
        inherited = options["pass_fds"]  # type: ignore[assignment]
        descriptor = os.dup(inherited[0])
        directory_descriptor = os.dup(inherited[1])
        started = threading.Event()
        process = mock.Mock()
        process.args = command
        process.pid = 4321
        process.returncode = None
        process.poll.return_value = None
        process.wait.side_effect = subprocess.TimeoutExpired(command, 0.01)
        process.stdin.close.side_effect = OSError("forced stdin close failure")
        process.stderr.close.side_effect = OSError("forced stderr close failure")

        def communicate(content: bytes, timeout: float) -> tuple[bytes, bytes]:
            def finish() -> None:
                try:
                    os.write(descriptor, content)
                    started.set()
                    release.wait(2)
                    os.fsync(descriptor)
                    os.stat(
                        Path(command[-3]).name,
                        dir_fd=directory_descriptor,
                        follow_symlinks=False,
                    )
                except OSError as error:
                    commit_errors.append(error)
                finally:
                    os.close(descriptor)
                    os.close(directory_descriptor)
                    finished.set()

            thread = threading.Thread(target=finish)
            threads.append(thread)
            thread.start()
            started.wait(1)
            raise subprocess.TimeoutExpired(command, timeout)

        process.communicate.side_effect = communicate
        return process

    return spawn


def replace_atomic_entry(path: Path, attacker: Path, replacement: str) -> None:
    if path.exists() or path.is_symlink():
        path.unlink()
    if replacement == "symlink":
        path.symlink_to(attacker)
    elif replacement == "hardlink":
        os.link(attacker, path)
    else:
        staged = path.with_name(f"{path.name}.{replacement}")
        staged.write_bytes(replacement.encode())
        if replacement == "rename":
            os.rename(staged, path)
        else:
            path.write_bytes(staged.read_bytes())
            staged.unlink()


def atomic_race_rename(
    raced_path: Path, attacker: Path, replacement: str
) -> Callable[[run_xcode_tests.AtomicWrite, str, str, int], None]:
    original = run_xcode_tests.rename_atomic_entries
    pending = True

    def rename(
        write: run_xcode_tests.AtomicWrite,
        source: str,
        destination: str,
        flags: int,
    ) -> None:
        nonlocal pending
        if pending:
            pending = False
            replace_atomic_entry(raced_path, attacker, replacement)
        original(write, source, destination, flags)

    return rename


def assert_atomic_race_outcome(
    test: unittest.TestCase,
    target: Path,
    temporary: Path,
    attacker: Path,
    raced_entry: str,
    replacement: str,
    had_destination: bool,
) -> None:
    test.assertEqual(attacker.read_bytes(), b"attacker")
    if raced_entry == "temporary":
        test.assertEqual(target.exists(), had_destination)
        if had_destination:
            test.assertEqual(target.read_bytes(), b"original")
        test.assertTrue(temporary.exists() or temporary.is_symlink())
        return
    test.assertFalse(temporary.exists() or temporary.is_symlink())
    if replacement == "symlink":
        test.assertEqual(target.readlink(), attacker)
    else:
        expected = b"attacker" if replacement == "hardlink" else replacement.encode()
        test.assertEqual(target.read_bytes(), expected)


def replace_atomic_directory(
    parent: Path, moved: Path, attacker_parent: Path, replacement: str
) -> None:
    parent.rename(moved)
    if replacement == "symlink":
        parent.symlink_to(attacker_parent, target_is_directory=True)
    else:
        parent.mkdir()
    (parent / "acknowledgement.json").write_bytes(b"attacker")


def atomic_directory_race(
    parent: Path,
    moved: Path,
    attacker_parent: Path,
    replacement: str,
    phase: str,
) -> Callable[[run_xcode_tests.AtomicWrite, str, str, int], None]:
    original = run_xcode_tests.rename_atomic_entries
    pending = True

    def rename(
        write: run_xcode_tests.AtomicWrite,
        source: str,
        destination: str,
        flags: int,
    ) -> None:
        nonlocal pending
        race = pending
        pending = False
        if race and phase == "during":
            replace_atomic_directory(parent, moved, attacker_parent, replacement)
        original(write, source, destination, flags)
        if race and phase == "after":
            replace_atomic_directory(parent, moved, attacker_parent, replacement)

    return rename


def assert_atomic_directory_race(
    test: unittest.TestCase, phase: str, replacement: str, original: bytes | None
) -> None:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        parent = root / "owned"
        parent.mkdir()
        moved = root / "moved"
        attacker_parent = root / "attacker"
        attacker_parent.mkdir()
        target = parent / "acknowledgement.json"
        if original is not None:
            target.write_bytes(original)
        write = run_xcode_tests.open_atomic_write(target)
        primary: BaseException | None = None
        try:
            run_xcode_tests.write_atomic_descriptor(write.descriptor, b"replacement")
            if phase == "before":
                replace_atomic_directory(parent, moved, attacker_parent, replacement)
                run_xcode_tests.commit_atomic_write(write)
            else:
                rename = atomic_directory_race(
                    parent, moved, attacker_parent, replacement, phase
                )
                with mock.patch.object(
                    run_xcode_tests, "rename_atomic_entries", side_effect=rename
                ):
                    run_xcode_tests.commit_atomic_write(write)
        except BaseException as error:
            primary = error
        finally:
            run_xcode_tests.close_atomic_write(write, primary)
        test.assertIsInstance(primary, OSError)
        test.assertEqual((parent / target.name).read_bytes(), b"attacker")
        test.assertEqual((moved / target.name).exists(), original is not None)
        if original is not None:
            test.assertEqual((moved / target.name).read_bytes(), original)
        test.assertEqual(list(moved.glob("acknowledgement.*.tmp")), [])


def assert_displaced_temp_replacement_rejected(
    test: unittest.TestCase, replacement: str
) -> None:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        target = root / "acknowledgement.json"
        target.write_bytes(b"original")
        temporary = explicit_atomic_temporary(target)
        attacker = root / "attacker.json"
        attacker.write_bytes(b"attacker")
        original_rename = run_xcode_tests.rename_atomic_entries
        pending = True

        def replace_after_rename(
            write: run_xcode_tests.AtomicWrite,
            source: str,
            destination: str,
            flags: int,
        ) -> None:
            nonlocal pending
            original_rename(write, source, destination, flags)
            if pending:
                pending = False
                replace_atomic_entry(temporary, attacker, replacement)

        with mock.patch.object(
            run_xcode_tests,
            "rename_atomic_entries",
            side_effect=replace_after_rename,
        ), test.assertRaises(OSError) as raised:
            run_xcode_tests.write_atomic_bytes(target, b"replacement", temporary)
        test.assertNotIn("rollback identity changed", str(raised.exception))
        test.assertIn("rollback identity changed", exception_evidence(raised.exception))
        test.assertEqual(target.read_bytes(), b"replacement")
        test.assertNotEqual(target.stat().st_ino, attacker.stat().st_ino)
        test.assertTrue(temporary.exists() or temporary.is_symlink())


def assert_rollback_substitution_rejected(
    test: unittest.TestCase, raced_entry: str
) -> None:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        target = root / "acknowledgement.json"
        target.write_bytes(b"original")
        temporary = explicit_atomic_temporary(target)
        attacker = root / "attacker.json"
        attacker.write_bytes(b"attacker")
        original_rename = run_xcode_tests.rename_atomic_entries
        original_fsync = os.fsync
        rename_calls = 0
        directory_syncs = 0

        def substitute_before_rollback(*arguments: object) -> None:
            nonlocal rename_calls
            rename_calls += 1
            if rename_calls == 2:
                raced = target if raced_entry == "destination" else temporary
                replace_atomic_entry(raced, attacker, "hardlink")
            original_rename(*arguments)  # type: ignore[arg-type]

        def fail_commit_sync(descriptor: int) -> None:
            nonlocal directory_syncs
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                directory_syncs += 1
                if directory_syncs == 1:
                    raise OSError("forced commit fsync failure")
            original_fsync(descriptor)

        with mock.patch.object(
            run_xcode_tests,
            "rename_atomic_entries",
            side_effect=substitute_before_rollback,
        ), mock.patch.object(
            run_xcode_tests.os, "fsync", side_effect=fail_commit_sync
        ), test.assertRaises(OSError) as raised:
            run_xcode_tests.write_atomic_bytes(target, b"replacement", temporary)
        test.assertEqual(str(raised.exception), "forced commit fsync failure")
        test.assertRegex(
            exception_evidence(raised.exception), "rollback failed.*identity changed"
        )
        if raced_entry == "destination":
            test.assertEqual(temporary.read_bytes(), b"original")
        else:
            test.assertEqual(target.read_bytes(), b"replacement")


# Cover three cold interpreter starts under load, but expire before the injected 30s hang.
BOUNDED_ATOMIC_TEST_SECONDS = 15.0
# Shorter deadline for intentional-hang tests: still covers cold starts + lead
# while cutting 3x15s dead waits to 3x3s.
BOUNDED_ATOMIC_HANG_DEADLINE_SECONDS = 3.0
# Injected hang duration in the child fixture below. Post-deadline slack must stay
# far below this so a return still proves the hang was killed, not awaited.
BOUNDED_ATOMIC_HANG_SECONDS = 30.0
# Loaded-host scheduling/KILL/reap grace after the absolute deadline. Justified by
# the 30s hang: deadline+5s still returns ~10s before a hang could finish naturally.
BOUNDED_ATOMIC_POST_DEADLINE_SLACK = 5.0
# Minimum lead of stage entry before deadline; rejects missed/last-instant injection.
BOUNDED_ATOMIC_STAGE_LEAD = 0.5


def listening_unix_socket(path: str) -> socket.socket:
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        listener.bind(path)
        listener.listen(1)
        listener.settimeout(BOUNDED_ATOMIC_TEST_SECONDS)
    except BaseException:
        listener.close()
        raise
    return listener


def read_until_eof(peer: socket.socket) -> bytes:
    peer.settimeout(BOUNDED_ATOMIC_TEST_SECONDS)
    chunks: list[bytes] = []
    while chunk := peer.recv(64):
        chunks.append(chunk)
    return b"".join(chunks)


# The directory synchronization child runs in isolated mode without site
# imports, so the control code goes in front of the child's program.
DIRECTORY_SYNC_CONTROL = textwrap.dedent(
    """
    import errno
    import json
    import os
    from pathlib import Path
    import time

    real_fsync = os.fsync
    def controlled_fsync(descriptor):
        control = Path(os.environ["POMODOROUGH_SYNC_CONTROL"])
        count = int(control.read_text()) if control.exists() else 0
        control.write_text(str(count + 1))
        actions = os.environ["POMODOROUGH_SYNC_ACTIONS"].split(",")
        action = actions[count] if count < len(actions) else "ok"
        with control.with_suffix(".stages").open("a") as stages:
            stages.write(json.dumps({"action": action, "pid": os.getpid(),
                                     "ready": time.monotonic()}) + "\\n")
        if action == "error":
            raise OSError(errno.EIO, "forced directory sync failure")
        if action == "hang":
            Path(os.environ["POMODOROUGH_SYNC_MARKER"]).write_text(str(os.getpid()))
            time.sleep(30)
        real_fsync(descriptor)
    os.fsync = controlled_fsync
    """
)


@contextmanager
def directory_sync_control(root: Path, actions: tuple[str, ...]) -> Iterator[None]:
    environment = {
        "POMODOROUGH_SYNC_ACTIONS": ",".join(actions),
        "POMODOROUGH_SYNC_CONTROL": str(root / "directory-sync-control"),
        "POMODOROUGH_SYNC_MARKER": str(root / "directory-sync-hung-pid"),
    }
    program = DIRECTORY_SYNC_CONTROL + run_xcode_tests.DIRECTORY_SYNC_PROGRAM
    with mock.patch.dict(os.environ, environment), mock.patch.object(
        run_xcode_tests, "DIRECTORY_SYNC_PROGRAM", program
    ):
        yield


def assert_sync_pid_reaped(
    test: unittest.TestCase,
    process_id: int,
    timeout: float = BOUNDED_ATOMIC_POST_DEADLINE_SLACK,
) -> None:
    # Production kill+wait is 0.05s-bounded; zombies stay signalable until
    # reaped, so poll briefly for kill delivery/reaping lag under load.
    # Cap stays 5x below the 25s hang-kill margin, so a true kill failure
    # (30s hang) still fails.
    reap_deadline = time.monotonic() + timeout
    while True:
        try:
            os.kill(process_id, 0)
        except ProcessLookupError:
            return
        except PermissionError:
            pass
        if time.monotonic() >= reap_deadline:
            break
        time.sleep(0.05)
    with test.assertRaises(ProcessLookupError):
        os.kill(process_id, 0)


def assert_hung_sync_reaped(test: unittest.TestCase, root: Path) -> None:
    process_id = int((root / "directory-sync-hung-pid").read_text())
    assert_sync_pid_reaped(test, process_id)


def assert_directory_sync_stages(
    test: unittest.TestCase,
    root: Path,
    actions: tuple[str, ...],
    deadline: float,
    finished: float,
    budget: float = BOUNDED_ATOMIC_TEST_SECONDS,
) -> None:
    stages = [
        json.loads(line)
        for line in (root / "directory-sync-control.stages").read_text().splitlines()
    ]
    test.assertEqual([stage["action"] for stage in stages], list(actions))
    for stage in stages:
        test.assertGreaterEqual(stage["ready"], deadline - budget)
        # Require time inside the injected stage, not merely arrival at timeout.
        test.assertLess(stage["ready"], deadline - BOUNDED_ATOMIC_STAGE_LEAD)
        assert_sync_pid_reaped(test, stage["pid"])
    if "hang" in actions:
        test.assertGreaterEqual(
            finished, deadline - run_xcode_tests.EVIDENCE_WRITER_CLEANUP_SECONDS - 0.1
        )
        # Bounded return: scheduler-tolerant slack, still far below awaiting the hang.
        test.assertLess(finished, deadline + BOUNDED_ATOMIC_POST_DEADLINE_SLACK)
        hang_ready = max(
            stage["ready"] for stage in stages if stage["action"] == "hang"
        )
        test.assertLess(
            finished,
            hang_ready + BOUNDED_ATOMIC_HANG_SECONDS - BOUNDED_ATOMIC_POST_DEADLINE_SLACK,
        )
    else:
        test.assertLess(finished, deadline)


HOSTED_ATTEMPT_WALL_TIMEOUT = (
    run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
    + run_xcode_tests.TIMEOUT_EVIDENCE_SECONDS
    + run_xcode_tests.LAUNCHCTL_AUTHENTICATION_SECONDS
    + run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS
    + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
    + run_xcode_tests.CONTAINMENT_HANDSHAKE_SECONDS
)


def simulated_launchctl_delay(
    delay: float,
) -> subprocess.CompletedProcess[str]:
    clock = [0.0]
    job = direct_job(Path("/tmp/ap13-launchctl-bootstrap"))

    def spawn(*_arguments: object, **options: object) -> run_xcode_tests.DirectJob:
        callback = options.get("authenticated")
        if not callable(callback):
            raise AssertionError("missing direct authentication callback")
        clock[0] = run_xcode_tests.LAUNCHCTL_AUTHENTICATION_SECONDS
        callback()
        return job

    def complete(
        _job: run_xcode_tests.DirectJob,
        timeout: float,
        _deadline: float,
        _cleanup_reserve: float,
    ) -> run_xcode_tests.DirectCompletion:
        clock[0] += min(delay, timeout)
        returncode = 0 if delay <= timeout + 1e-9 else None
        return run_xcode_tests.DirectCompletion(returncode, "", "", None)

    total_deadline = (
        run_xcode_tests.LAUNCHCTL_AUTHENTICATION_SECONDS
        + run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS
        + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
    )
    with mock.patch.object(
        run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
    ), mock.patch.object(
        run_xcode_tests, "spawn_direct_job", side_effect=spawn
    ), mock.patch.object(
        run_xcode_tests, "complete_direct_job", side_effect=complete
    ):
        return run_xcode_tests.launchctl_run(
            [], total_deadline, run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS
        )


def direct_frame(
    key: bytes, sequence: int, payload: dict[str, object]
) -> bytes:
    authenticated = run_xcode_tests.direct_message_bytes(sequence, payload)
    message = {
        "mac": run_xcode_tests.hmac.new(
            key, authenticated, run_xcode_tests.hashlib.sha256
        ).hexdigest(),
        "payload": payload,
        "sequence": sequence,
    }
    return run_xcode_tests.json.dumps(
        message, separators=(",", ":"), sort_keys=True
    ).encode() + b"\n"


def apply_authenticated_direct_payload(
    channel: run_xcode_tests.DirectChannel,
    payload: dict[str, object],
    deadline: float | None = None,
) -> None:
    frame = direct_frame(channel.key, channel.sequence + 1, payload)
    run_xcode_tests.apply_direct_message(
        channel, frame.removesuffix(b"\n"), deadline
    )


def darwin_direct_identity(
    pid: int, start_abstime: int, pid_version: int
) -> run_xcode_tests.ProcessIdentity:
    audit_token = [0] * 8
    audit_token[5], audit_token[7] = pid, pid_version
    return run_xcode_tests.ProcessIdentity(pid, (start_abstime, 0), tuple(audit_token))


def darwin_unique_info(
    unique_id: int, pid_version: int
) -> run_xcode_tests.ProcUniqueIdentifierInfo:
    info = run_xcode_tests.ProcUniqueIdentifierInfo()
    info.p_uniqueid = unique_id
    info.p_idversion = pid_version
    return info


def spawn_execing_socket_peer(
    socket_path: Path, gate_descriptor: int
) -> subprocess.Popen[bytes]:
    exec_source = "import os,sys,time;os.write(int(sys.argv[1]),b'x');time.sleep(30)"
    child_source = textwrap.dedent(
        """
        import os
        import socket
        import sys

        peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        peer.connect(sys.argv[1])
        peer.set_inheritable(True)
        os.read(int(sys.argv[2]), 1)
        os.execv(sys.executable, [sys.executable, "-c", sys.argv[3], str(peer.fileno())])
        """
    )
    return subprocess.Popen(
        [sys.executable, "-c", child_source, str(socket_path), str(gate_descriptor), exec_source],
        pass_fds=(gate_descriptor,),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def await_execed_wrapper_identity(
    process: subprocess.Popen[bytes],
    accepted: run_xcode_tests.ProcessIdentity,
    deadline: float,
) -> run_xcode_tests.ProcessIdentity:
    while time.monotonic() < deadline:
        current = run_xcode_tests.direct_process_identity(process.pid)
        if current is not None and current.audit_token != accepted.audit_token:
            if run_xcode_tests.peer_identity_covers_exec_report(accepted, current):
                return current
        time.sleep(run_xcode_tests.bounded_wait(deadline, 0.01))
    raise AssertionError("wrapper exec identity unavailable")


def exercise_real_wrapper_peer_binding() -> tuple[
    run_xcode_tests.ProcessIdentity, run_xcode_tests.ProcessIdentity
]:
    with tempfile.TemporaryDirectory() as directory:
        socket_path = Path(directory) / "wrapper.sock"
        listener = run_xcode_tests.open_direct_listener(socket_path)
        gate_read, gate_write = os.pipe()
        process = spawn_execing_socket_peer(socket_path, gate_read)
        os.close(gate_read)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper_ready=True,
            wrapper_listener=listener.detach(),
            wrapper_socket_path=socket_path,
            peer_identity_required=True,
        )
        try:
            deadline = time.monotonic() + 5
            with mock.patch.object(run_xcode_tests, "pump_direct_channel"):
                accepted = run_xcode_tests.await_direct_identity(
                    channel, process, deadline
                )
            os.write(gate_write, b"1")
            peer_descriptor = run_xcode_tests.direct_descriptor(channel.wrapper_peer)
            ready, _, _ = select.select([peer_descriptor], [], [], 1)
            if ready != [peer_descriptor] or os.read(peer_descriptor, 1) != b"x":
                raise AssertionError("exec wrapper peer unavailable")
            return accepted, await_execed_wrapper_identity(process, accepted, deadline)
        finally:
            listener.close()
            os.close(gate_write)
            run_xcode_tests.close_direct_channel(channel)
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)


def darwin_descendant_fixture() -> tuple[
    run_xcode_tests.ProcessIdentity,
    list[int],
    dict[int, run_xcode_tests.DarwinDirectAncestry],
    set[run_xcode_tests.ProcessIdentity],
]:
    root = darwin_direct_identity(900, 90_000, 77)
    process_ids = [root.pid]
    records = {
        root.pid: run_xcode_tests.DarwinDirectAncestry(root, 1, 0, 0)
    }
    expected: set[run_xcode_tests.ProcessIdentity] = set()

    def add_identity(pid: int, unique_id: int, parent_unique_id: int) -> None:
        identity = darwin_direct_identity(pid, pid * 10, pid + 1_000_000)
        process_ids.append(pid)
        records[pid] = run_xcode_tests.DarwinDirectAncestry(
            identity, unique_id, parent_unique_id, 0
        )
        expected.add(identity)

    parent_unique_id = records[root.pid].unique_id
    for level in range(40):
        for branch in range(3):
            leaf_id = 10_000 + level * 3 + branch
            add_identity(20_000 + leaf_id, leaf_id, parent_unique_id)
        chain_id = level + 2
        add_identity(1_000 + level, chain_id, parent_unique_id)
        parent_unique_id = chain_id
    return root, process_ids, records, expected


def launchd_service_pid(label: str) -> int | None:
    result = subprocess.run(
        ["/bin/launchctl", "print", f"gui/{os.getuid()}/{label}"],
        capture_output=True,
        check=False,
        text=True,
    )
    match = re.search(r"^\s*pid = (\d+)$", result.stdout, re.MULTILINE)
    return int(match.group(1)) if match else None


def launchd_service_identity(
    label: str, expected_executable: str
) -> run_xcode_tests.ProcessIdentity | None:
    pid = launchd_service_pid(label)
    if pid is None:
        return None
    identity = run_xcode_tests.process_identity(pid)
    result = subprocess.run(
        ["/bin/ps", "-p", str(pid), "-o", "comm="],
        capture_output=True,
        check=False,
        text=True,
    )
    if identity is None or result.returncode or result.stdout.strip() != expected_executable:
        return None
    if launchd_service_pid(label) != pid:
        return None
    return identity if run_xcode_tests.process_identity(pid) == identity else None


def wait_for_launchd_service_identity(
    label: str, expected_executable: str
) -> run_xcode_tests.ProcessIdentity:
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline:
        identity = launchd_service_identity(label, expected_executable)
        if identity is not None:
            return identity
        time.sleep(min(0.01, max(0, deadline - time.monotonic())))
    raise AssertionError(
        f"launchd service did not stabilize as {expected_executable}: {label}"
    )


def remove_test_launchd_service(
    label: str, identity: run_xcode_tests.ProcessIdentity | None
) -> None:
    subprocess.run(
        ["/bin/launchctl", "remove", label],
        capture_output=True,
        check=False,
        text=True,
    )
    if identity is None:
        return
    deadline = time.monotonic() + 2
    while run_xcode_tests.identity_is_live(identity) and time.monotonic() < deadline:
        time.sleep(0.01)
    if run_xcode_tests.process_identity(identity.pid) == identity:
        run_xcode_tests.signal_identity(identity, signal.SIGKILL)


RUNNER_RETAIN_JOB_ROOT = run_xcode_tests.retain_job_root


def recording_job_retention(
    retained: list[run_xcode_tests.LaunchdJob],
) -> Callable[[list[str], run_xcode_tests.LaunchdJob], None]:
    def retain(errors: list[str], job: run_xcode_tests.LaunchdJob) -> None:
        retained.append(job)
        RUNNER_RETAIN_JOB_ROOT(errors, job)

    return retain


def boot_out_runner_label(label: str) -> str | None:
    # Returns why the label may still be loaded, or None once it is gone.
    if sys.platform != "darwin":
        return None
    try:
        result = subprocess.run(
            ["/bin/launchctl", "bootout", f"gui/{os.getuid()}/{label}"],
            capture_output=True,
            check=False,
            text=True,
            timeout=30,
        )
    except subprocess.TimeoutExpired:
        return f"{label}: bootout timed out"
    if result.returncode and not run_xcode_tests.bootout_result_is_absent(result):
        return f"{label}: bootout exited {result.returncode}: {result.stderr.strip()}"
    return None


def boot_out_retained_jobs(retained: list[run_xcode_tests.LaunchdJob]) -> None:
    # When cleanup fails, for example on a direct handshake timeout under
    # load, the runner keeps the job on purpose and names it on stderr. Only
    # the jobs it named in this test are booted out: other runners on the host
    # keep theirs. Only roots the runner created are removed; a fixture root
    # belongs to its test.
    failures: list[str] = []
    for job in retained:
        failure = boot_out_runner_label(job.label)
        if failure is not None:
            failures.append(failure)
        elif job.root.name.startswith("pomodorough-xcode-tests-"):
            run_xcode_tests.remove_job_root(job.root)
    if failures:
        raise AssertionError(f"retained launchd job left loaded: {'; '.join(failures)}")


def submit_sleeping_service(
    test: unittest.TestCase, label: str
) -> run_xcode_tests.ProcessIdentity:
    started = subprocess.run(
        ["/bin/launchctl", "submit", "-l", label, "--", "/bin/sleep", "60"],
        capture_output=True,
        check=False,
        text=True,
    )
    test.assertEqual(started.returncode, 0, started.stderr)
    return wait_for_launchd_service_identity(label, "/bin/sleep")


def launchd_service_is_absent(label: str) -> bool:
    result = subprocess.run(
        ["/bin/launchctl", "print", f"gui/{os.getuid()}/{label}"],
        capture_output=True,
        check=False,
        text=True,
    )
    return run_xcode_tests.service_is_absent(result)


# The runner puts lifecycle sockets at
# <TMPDIR>/pomodorough-xcode-lifecycle-XXXXXXXX/tp.sock, and sun_path holds
# 103 bytes before its terminator.
RUNNER_SOCKET_SUFFIX_BYTES = len("/pomodorough-xcode-lifecycle-XXXXXXXX/tp.sock")
SUN_PATH_BYTES = 103
# The contained target starts a sleeper in its own session, as an escaped
# descendant, then publishes the three pids the runner must clean up.
SIGTERM_TARGET = """\
import json
import os
import subprocess
import sys
import time

sleeper = subprocess.Popen(["/bin/sleep", "120"], start_new_session=True)
ready = sys.argv[1]
launched = {"wrapper": os.getppid(), "target": os.getpid(), "sleeper": sleeper.pid}
with open(ready + ".partial", "w", encoding="utf-8") as stream:
    json.dump(launched, stream)
os.replace(ready + ".partial", ready)
time.sleep(120)
"""
SIGTERM_REPORT = "classification=runner-terminated; signal=SIGTERM"
SETUP_INFRASTRUCTURE_REPORT = "classification=simulator-infrastructure-failure"
CONTAINMENT_CLEANUP_FAILURE_REPORT = "classification=containment-cleanup-failure"
# Under load, launchctl can time out before the contained job starts. Such an
# attempt carries no SIGTERM result, so a clean one is retried, at most this
# many attempts in all.
SIGTERM_SETUP_ATTEMPTS = 3


class SigtermSetupFailure(AssertionError):
    """The runner exited before the test sent SIGTERM.

    Nothing in such an attempt is a SIGTERM result, so it fails under its own
    name and never as a containment leak.
    """

    def __init__(self, detail: str, retryable: bool) -> None:
        super().__init__(f"SIGTERM setup failure, not a SIGTERM result: {detail}")
        self.retryable = retryable


def private_runner_tmpdir() -> Path:
    # A private TMPDIR attributes every runner root and contained job to one
    # test. Its name stays short so the runner sockets still fit.
    base = Path(tempfile.gettempdir())
    for index in range(100):
        private = base / f"t{index}"
        if len(os.fsencode(private)) + RUNNER_SOCKET_SUFFIX_BYTES > SUN_PATH_BYTES:
            break
        try:
            private.mkdir(mode=0o700)
        except FileExistsError:
            continue
        return private
    raise AssertionError(f"no private TMPDIR under {base} fits the runner sockets")


def launchctl_print(target: str) -> str:
    return subprocess.run(
        ["/bin/launchctl", "print", target],
        capture_output=True,
        check=False,
        text=True,
    ).stdout


def private_runner_labels(private: Path) -> list[str]:
    # A contained job's program arguments name its root under the runner's
    # TMPDIR, so the private TMPDIR attributes the job to one test.
    domain = f"gui/{os.getuid()}"
    labels = sorted(
        set(re.findall(r"com\.pomodorough\.xcode-tests\.[0-9a-f]{32}", launchctl_print(domain)))
    )
    return [
        label for label in labels if f"{private}/" in launchctl_print(f"{domain}/{label}")
    ]


def private_runner_roots(private: Path) -> list[str]:
    return sorted(path.name for path in private.glob("pomodorough-xcode-*"))


def processes_naming(text: str) -> list[str]:
    listing = subprocess.run(
        ["/bin/ps", "-axww", "-o", "pid=,command="],
        capture_output=True,
        check=False,
        text=True,
    ).stdout
    return [line.strip() for line in listing.splitlines() if text in line]


def start_sigterm_runner(private: Path, work: Path) -> subprocess.Popen[bytes]:
    target = work / "target.py"
    target.write_text(SIGTERM_TARGET, encoding="utf-8")
    command = [
        sys.executable,
        str(RUNNER),
        "--idle-timeout",
        str(HOSTED_ATTEMPT_WALL_TIMEOUT),
        "--wall-timeout",
        str(HOSTED_ATTEMPT_WALL_TIMEOUT + 60),
        "--log-path",
        str(work / "xcodebuild.log"),
        "--diagnostics-dir",
        str(work / "diagnostics"),
        "--completion-marker",
        "never printed",
        "--",
        sys.executable,
        str(target),
        str(work / "ready.json"),
    ]
    # stderr goes to a file, so a full pipe cannot stall the runner's cleanup.
    with (work / "runner-stderr.txt").open("wb") as stderr:
        return subprocess.Popen(
            command,
            env={**os.environ, "TMPDIR": str(private)},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=stderr,
        )


def wait_for_sigterm_target(
    runner: subprocess.Popen[bytes], ready: Path
) -> dict[str, int]:
    deadline = time.monotonic() + 30
    while not ready.exists():
        if runner.poll() is not None:
            raise AssertionError(f"runner exited {runner.returncode} before its job started")
        if time.monotonic() >= deadline:
            raise AssertionError("contained job did not start within 30 seconds")
        time.sleep(0.05)
    return json.loads(ready.read_text(encoding="utf-8"))


def send_sigterm(runner: subprocess.Popen[bytes], burst: bool) -> int:
    # A burst repeats SIGTERM every 10 ms until the runner exits, so repeats
    # land during its cleanup, its report and its exit.
    sent = 0
    while runner.poll() is None and sent < (500 if burst else 1):
        os.kill(runner.pid, signal.SIGTERM)
        sent += 1
        if burst:
            time.sleep(0.01)
    return sent


def release_sigterm_fixture(
    runner: subprocess.Popen[bytes] | None,
    private: Path,
    identities: list[run_xcode_tests.ProcessIdentity | None],
) -> None:
    # A runner without SIGTERM cleanup leaves its job loaded and its
    # descendants running; release them before the TMPDIR goes.
    if runner is not None and runner.poll() is None:
        runner.kill()
        runner.wait()
    for label in private_runner_labels(private):
        subprocess.run(
            ["/bin/launchctl", "bootout", f"gui/{os.getuid()}/{label}"],
            capture_output=True,
            check=False,
        )
    for identity in identities:
        kill_live_identity(identity)
    shutil.rmtree(private, ignore_errors=True)


def sigterm_runner_stderr(work: Path) -> str:
    return (work / "runner-stderr.txt").read_text(encoding="utf-8", errors="replace")


def sigterm_leftovers(
    private: Path, identities: list[run_xcode_tests.ProcessIdentity | None]
) -> dict[str, object]:
    return {
        "loaded jobs": private_runner_labels(private),
        "roots": private_runner_roots(private),
        "live descendants": [
            identity.pid
            for identity in identities
            if identity is not None and not wait_for_identity_exit(identity, 2)
        ],
        "processes naming TMPDIR": processes_naming(f"{private}/"),
    }


def sigterm_outcome(
    runner: subprocess.Popen[bytes],
    private: Path,
    identities: list[run_xcode_tests.ProcessIdentity | None],
    stderr: str,
) -> dict[str, object]:
    return {
        "returncode": runner.returncode,
        "terminated report": SIGTERM_REPORT in stderr,
        "cleanup failure report": CONTAINMENT_CLEANUP_FAILURE_REPORT in stderr,
        **sigterm_leftovers(private, identities),
    }


def sigterm_setup_failure(
    runner: subprocess.Popen[bytes],
    private: Path,
    work: Path,
    identities: list[run_xcode_tests.ProcessIdentity | None],
    error: AssertionError,
) -> SigtermSetupFailure:
    """Classify a runner that exited before the test sent SIGTERM.

    Only a clean pre-test infrastructure exit, such as launchctl timing out
    under load, is retryable. A retained job, root or process is a leak, and
    any other exit is a runner failure, so neither is retried.
    """
    stderr = sigterm_runner_stderr(work)
    ready = work / "ready.json"
    if not identities and ready.exists():
        # The job started as the runner failed, so its processes are leftovers.
        launched = json.loads(ready.read_text(encoding="utf-8"))
        identities.extend(
            run_xcode_tests.direct_process_identity(pid) for pid in launched.values()
        )
    leftovers = sigterm_leftovers(private, identities)
    retryable = (
        runner.returncode == run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
        and SETUP_INFRASTRUCTURE_REPORT in stderr
        and CONTAINMENT_CLEANUP_FAILURE_REPORT not in stderr
        and not any(leftovers.values())
    )
    return SigtermSetupFailure(
        f"{error}; runner exit {runner.returncode}; leftovers {leftovers}\n{stderr}", retryable
    )


NO_SIGTERM_LEFTOVERS: dict[str, object] = {
    "loaded jobs": [],
    "roots": [],
    "live descendants": [],
    "processes naming TMPDIR": [],
}


class FakeSigtermRunner:
    """A runner process with a fixed exit status; None means still running."""

    def __init__(self, returncode: int | None) -> None:
        self.returncode = returncode

    def poll(self) -> int | None:
        return self.returncode


def terminating_cleanup(finished: list[str], name: str) -> mock.Mock:
    """A cleanup step that SIGTERM reaches part way through.

    It returns an empty error list for callers that expect one.
    """

    def step(*_arguments: object, **_options: object) -> list[str]:
        run_xcode_tests.request_termination(signal.SIGTERM, None)
        finished.append(name)
        return []

    return mock.Mock(side_effect=step)


def first_fence_terminates() -> Callable[[object], None]:
    # SIGTERM lands as the first cleanup block starts, before it defers.
    enter = run_xcode_tests.TerminationDeferred.__enter__
    entered: list[object] = []

    def entry(fence: object) -> None:
        if not entered:
            entered.append(fence)
            run_xcode_tests.request_termination(signal.SIGTERM, None)
        enter(fence)

    return entry


def fresh_termination() -> AbstractContextManager[run_xcode_tests.TerminationState]:
    return mock.patch.object(
        run_xcode_tests, "TERMINATION", run_xcode_tests.TerminationState()
    )


class XcodeTestRunnerTests(unittest.TestCase):
    def setUp(self) -> None:
        # Flush cyclic garbage (exception tracebacks holding descriptor
        # owners) before each test so a late finalizer cannot fire inside a
        # later test's os.close recording window.
        gc.collect()
        retained: list[run_xcode_tests.LaunchdJob] = []
        retention = mock.patch.object(
            run_xcode_tests, "retain_job_root", recording_job_retention(retained)
        )
        retention.start()
        self.addCleanup(retention.stop)
        self.addCleanup(boot_out_retained_jobs, retained)

    def tearDown(self) -> None:
        # Release this test's traceback-held owners now, outside any mock.
        gc.collect()
        self.assertEqual(reap_tracked_direct_wrappers(), [], "test left a live direct wrapper")

    def test_available_simulator_prefers_booted_and_binds_exact_udid(self) -> None:
        inventory = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 17", "udid": "SHUTDOWN", "state": "Shutdown", "isAvailable": True},
                    {"name": "iPhone 17", "udid": "BOOTED", "state": "Booted", "isAvailable": True},
                ]
            }
        }
        args = argparse.Namespace(
            simulator_destination=run_xcode_tests.parse_simulator_destination(
                "platform=iOS Simulator,name=iPhone 17"
            )
        )
        result = subprocess.CompletedProcess([], 0, run_xcode_tests.json.dumps(inventory), "")
        with mock.patch.object(run_xcode_tests, "lifecycle_command", return_value=result):
            udid, state = run_xcode_tests.available_simulator(args)
        command = run_xcode_tests.bind_simulator_destination(
            ["xcodebuild", "-destination", "platform=iOS Simulator,name=iPhone 17"], udid
        )
        self.assertEqual((udid, state), ("BOOTED", "Booted"))
        self.assertEqual(command[-1], "platform=iOS Simulator,id=BOOTED")

    def test_exact_id_and_os_destination_is_preserved(self) -> None:
        destination = "platform=iOS Simulator,id=EXACT,OS=18.5"
        inventory = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
                    {"name": "iPhone 16", "udid": "EXACT", "state": "Shutdown", "isAvailable": True}
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 17", "udid": "WRONG", "state": "Booted", "isAvailable": True}
                ],
            }
        }
        args = argparse.Namespace(
            simulator_destination=run_xcode_tests.parse_simulator_destination(destination)
        )
        result = subprocess.CompletedProcess([], 0, run_xcode_tests.json.dumps(inventory), "")
        with mock.patch.object(run_xcode_tests, "lifecycle_command", return_value=result):
            selected = run_xcode_tests.available_simulator(args)
        command = ["xcodebuild", "-destination", destination]
        self.assertEqual(selected, ("EXACT", "Shutdown"))
        self.assertEqual(run_xcode_tests.bind_simulator_destination(command, "EXACT"), command)

    def test_os_constraint_ignores_booted_device_from_wrong_runtime(self) -> None:
        inventory = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
                    {"name": "iPhone 17", "udid": "MATCH", "state": "Shutdown", "isAvailable": True}
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 17", "udid": "WRONG", "state": "Booted", "isAvailable": True}
                ],
            }
        }
        destination = "platform=iOS Simulator,name=iPhone 17,OS=18.5"
        args = argparse.Namespace(
            simulator_destination=run_xcode_tests.parse_simulator_destination(destination)
        )
        result = subprocess.CompletedProcess([], 0, run_xcode_tests.json.dumps(inventory), "")
        with mock.patch.object(run_xcode_tests, "lifecycle_command", return_value=result):
            self.assertEqual(run_xcode_tests.available_simulator(args), ("MATCH", "Shutdown"))

    def test_missing_os_selects_latest_runtime_before_booted_preference(self) -> None:
        inventory = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
                    {"name": "iPhone 17", "udid": "OLD", "state": "Booted", "isAvailable": True}
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 17", "udid": "LATEST", "state": "Shutdown", "isAvailable": True}
                ],
            }
        }
        destination = "platform=iOS Simulator,name=iPhone 17"
        args = argparse.Namespace(
            simulator_destination=run_xcode_tests.parse_simulator_destination(destination)
        )
        result = subprocess.CompletedProcess([], 0, run_xcode_tests.json.dumps(inventory), "")
        with mock.patch.object(run_xcode_tests, "lifecycle_command", return_value=result):
            selected = run_xcode_tests.available_simulator(args)
        command = ["xcodebuild", "-destination", destination]
        self.assertEqual(selected, ("LATEST", "Shutdown"))
        self.assertEqual(
            run_xcode_tests.bind_simulator_destination(command, "LATEST")[-1],
            "platform=iOS Simulator,id=LATEST",
        )

    def test_exact_id_is_rejected_when_latest_runtime_conflicts(self) -> None:
        inventory = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
                    {"name": "iPhone 17", "udid": "OLD", "state": "Booted", "isAvailable": True}
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 17", "udid": "NEW", "state": "Shutdown", "isAvailable": True}
                ],
            }
        }
        destination = "platform=iOS Simulator,name=iPhone 17,id=OLD,OS=latest"
        args = argparse.Namespace(
            simulator_destination=run_xcode_tests.parse_simulator_destination(destination)
        )
        result = subprocess.CompletedProcess([], 0, run_xcode_tests.json.dumps(inventory), "")
        with mock.patch.object(run_xcode_tests, "lifecycle_command", return_value=result):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "no available simulator"
            ):
                run_xcode_tests.available_simulator(args)

    def test_exact_id_without_os_selects_device_on_older_runtime(self) -> None:
        # The SE18 CI job names its device only by id. A same-named device on the
        # newer runtime must not pull an id-bound destination to latest.
        se_name = "iPhone SE (3rd generation)"
        inventory = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-18-6": [
                    {"name": se_name, "udid": "SE", "state": "Booted", "isAvailable": True}
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 17", "udid": "NEW", "state": "Booted", "isAvailable": True},
                    {"name": se_name, "udid": "SE26", "state": "Shutdown", "isAvailable": True},
                ],
            }
        }
        result = subprocess.CompletedProcess([], 0, run_xcode_tests.json.dumps(inventory), "")
        for destination, expected in (
            ("platform=iOS Simulator,id=SE", ("SE", "Booted")),
            (f"platform=iOS Simulator,name={se_name},id=SE", ("SE", "Booted")),
            ("platform=iOS Simulator,id=GONE", None),
        ):
            args = argparse.Namespace(
                simulator_destination=run_xcode_tests.parse_simulator_destination(destination)
            )
            with self.subTest(destination=destination), mock.patch.object(
                run_xcode_tests, "lifecycle_command", return_value=result
            ):
                if expected is None:
                    with self.assertRaisesRegex(
                        run_xcode_tests.SimulatorLifecycleError, "no available simulator"
                    ):
                        run_xcode_tests.available_simulator(args)
                    continue
                self.assertEqual(run_xcode_tests.available_simulator(args), expected)
                command = ["xcodebuild", "-destination", destination]
                self.assertEqual(run_xcode_tests.bind_simulator_destination(command, "SE"), command)

    def test_arch_constraint_is_preserved_when_binding_exact_simulator(self) -> None:
        args = argparse.Namespace(
            command=[
                "xcodebuild",
                "-destination",
                "platform=iOS Simulator,name=iPhone 17,arch=arm64",
            ],
            simulator_name=None,
            result_bundle_path=Path("/tmp/result.xcresult"),
        )
        run_xcode_tests.configure_simulator(args)
        self.assertEqual(args.simulator_destination.architecture, "arm64")
        self.assertEqual(
            run_xcode_tests.bind_simulator_destination(args.command, "EXACT")[-1],
            "platform=iOS Simulator,id=EXACT,arch=arm64",
        )

    def test_incompatible_simulator_architecture_fails_closed(self) -> None:
        destination = "platform=iOS Simulator,name=iPhone 17,arch=ppc64"
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError, "unsupported.*architecture"
        ):
            run_xcode_tests.parse_simulator_destination(destination)

    def test_unknown_simulator_constraint_fails_closed(self) -> None:
        destination = "platform=iOS Simulator,name=iPhone 17,custom=value"
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError, "unsupported.*custom"
        ):
            run_xcode_tests.parse_simulator_destination(destination)

    def test_simulator_configuration_comes_from_existing_xcode_command(self) -> None:
        args = argparse.Namespace(
            command=[
                "xcodebuild",
                "-destination",
                "platform=iOS Simulator,name=iPhone 17",
                "-resultBundlePath",
                "/tmp/result.xcresult",
            ],
            simulator_name=None,
            result_bundle_path=None,
        )
        run_xcode_tests.configure_simulator(args)
        self.assertEqual(args.simulator_name, "iPhone 17")
        self.assertEqual(args.result_bundle_path, Path("/tmp/result.xcresult"))

    def test_lifecycle_timeout_fails_closed_with_diagnostics(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            timeout = subprocess.TimeoutExpired(["xcrun", "simctl"], 120, output="partial")
            with mock.patch.object(run_xcode_tests, "lifecycle_process", side_effect=timeout):
                with self.assertRaises(run_xcode_tests.SimulatorLifecycleError):
                    run_xcode_tests.lifecycle_command(args, "health", ["xcrun", "simctl"])
            evidence = (args.diagnostics_dir / "simulator-lifecycle.log").read_text()
        self.assertIn("## health", evidence)
        self.assertIn("returncode=None", evidence)
        self.assertIn("partial", evidence)

    def test_handshake_timeout_records_wrapper_lifecycle(self) -> None:
        # Hosted run 40834751768 left no record of the wrapper that missed
        # its handshake. The record is diagnostics only: the error text and
        # type that select the infrastructure exit stay the same.
        wrapper = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        self.addCleanup(wrapper.wait)
        self.addCleanup(wrapper.kill)
        with self.subTest(wrapper="alive"):
            cpu = r"\d+\.\d{3}s" if run_xcode_tests.LIBPROC is not None else "unavailable"
            recorded, evidence = recorded_handshake_failure(wrapper)
            self.assertIs(type(recorded), run_xcode_tests.DirectHandshakeTimeout)
            self.assertEqual(str(recorded), "direct wrapper handshake timeout")
            self.assertRegex(
                evidence,
                r"## wait-for-simulator-boot\n.*\nreturncode=None\nstdout:\n\nstderr:\n"
                r"direct wrapper handshake timeout: elapsed=30\.000s "
                rf"wrapper_pid={wrapper.pid} wrapper=alive wrapper_cpu={cpu} "
                r"events=0 buffered_bytes=5 channel=open\n$",
            )
        with self.subTest(wrapper="exits in the last poll interval"):
            if run_xcode_tests.LIBPROC is None:
                self.skipTest("requires Darwin process accounting")
            # The spin pins tick-to-second conversion; WNOWAIT pins reading
            # CPU time before poll() reaps the exited wrapper.
            spin = "import sys, time\nwhile time.process_time() < 0.2: pass\nsys.stdin.read()"
            exiting = subprocess.Popen([sys.executable, "-c", spin], stdin=subprocess.PIPE)
            self.addCleanup(exiting.wait)

            def exit_unreaped() -> None:
                assert exiting.stdin is not None
                exiting.stdin.close()
                os.waitid(os.P_PID, exiting.pid, os.WEXITED | os.WNOWAIT)

            _, evidence = recorded_handshake_failure(exiting, exit_unreaped)
            match = re.search(r"wrapper=exited 0 wrapper_cpu=(\d+\.\d{3})s events=0 ", evidence)
            self.assertIsNotNone(match, evidence)
            assert match is not None
            self.assertGreaterEqual(float(match.group(1)), 0.2)
        with tempfile.TemporaryDirectory() as directory:
            unwritable = simulator_args(Path(directory))
            unrecorded = silent_handshake_failure(unwritable, wrapper)
        self.assertIs(type(unrecorded), run_xcode_tests.DirectHandshakeTimeout)
        self.assertEqual(str(unrecorded), "direct wrapper handshake timeout")
        self.assertIn(
            "handshake evidence write failed: [Errno 2] No such file or directory",
            exception_evidence(unrecorded),
        )

    def test_lifecycle_timeout_terminates_real_descendant(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            args.wall_deadline = lifecycle_test_deadline()
            source = (
                "import subprocess,sys,time; "
                "child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'],"
                "start_new_session=True); "
                "print(f'CHILD_PID={child.pid}',flush=True); time.sleep(30)"
            )
            # Direct-job startup is ~0.3s locally and slower on hosted
            # runners; 0.2s raced cleanup SIGINT against the target print
            # and flaked with missing CHILD_PID. 5s still forces a timeout
            # (sleep is 30s) while giving slow hosts margin to print.
            with self.assertRaises(run_xcode_tests.SimulatorLifecycleError):
                run_xcode_tests.lifecycle_command(
                    args, "leaking-command", [sys.executable, "-c", source], timeout=5.0
                )
            evidence = (args.diagnostics_dir / "simulator-lifecycle.log").read_text()
        match = re.search(r"CHILD_PID=(\d+)", evidence)
        self.assertIsNotNone(match, f"missing CHILD_PID in evidence:\n{evidence[-2000:]}")
        assert match is not None
        child_pid = int(match.group(1))
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_lifecycle_nonzero_exit_terminates_detached_descendant(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            args.wall_deadline = lifecycle_test_deadline()
            source = (
                "import subprocess,sys,time; "
                "child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'],"
                "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
                "print(f'CHILD_PID={child.pid}',flush=True); time.sleep(0.05); raise SystemExit(7)"
            )
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "exited 7"
            ):
                run_xcode_tests.lifecycle_command(
                    args, "failing-command", [sys.executable, "-c", source]
                )
            evidence = (args.diagnostics_dir / "simulator-lifecycle.log").read_text()
        match = re.search(r"CHILD_PID=(\d+)", evidence)
        self.assertIsNotNone(match)
        assert match is not None
        child_pid = int(match.group(1))
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_lifecycle_success_terminates_detached_descendant(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            args.wall_deadline = lifecycle_test_deadline()
            source = (
                "import subprocess,sys; "
                "child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'],"
                "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
                "print(f'CHILD_PID={child.pid}',flush=True)"
            )
            try:
                result = run_xcode_tests.lifecycle_command(
                    args, "successful-command", [sys.executable, "-c", source]
                )
            except run_xcode_tests.SimulatorLifecycleError:
                print((args.diagnostics_dir / "simulator-lifecycle.log").read_text())
                raise
            child_pid = int(result.stdout.removeprefix("CHILD_PID=").strip())
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_successful_parent_cannot_escape_by_stripping_marker(self) -> None:
        source = (
            "import os,subprocess,sys; "
            "code=\"import os,time; "
            "os.environ.pop('POMODOROUGH_PROCESS_CONTAINMENT',None); "
            "os.environ.clear(); time.sleep(30)\"; "
            "child=subprocess.Popen([sys.executable,'-c',code],"
            "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
            "print(f'CHILD_PID={child.pid}',flush=True)"
        )
        for iteration in range(20):
            with self.subTest(iteration=iteration):
                child_pid = self.successful_command_child_pid(source)
                self.assertTrue(self.wait_until_process_exits(child_pid))

    def test_target_sidecar_tampering_cannot_hide_detached_child(self) -> None:
        operations = {
            "missing": None,
            "corrupt": "{corrupt",
            "forged": '{"resource_coalition_id":1}',
        }
        for name, replacement in operations.items():
            for iteration in range(5):
                with self.subTest(name=name, iteration=iteration):
                    child_pid = self.cleanup_after_sidecar_tamper(replacement)
                    self.assertTrue(self.wait_until_process_exits(child_pid))

    def test_late_short_lived_intermediary_descendant_is_cleaned(self) -> None:
        for iteration in range(30):
            with self.subTest(iteration=iteration), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                args = simulator_args(root)
                args.diagnostics_dir.mkdir()
                args.wall_deadline = lifecycle_test_deadline()
                pid_path = root / "grandchild.pid"
                grandchild = "import time; time.sleep(30)"
                intermediary = (
                    "import pathlib,subprocess,sys; "
                    f"child=subprocess.Popen([sys.executable,'-c',{grandchild!r}],"
                    "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
                    "pathlib.Path(sys.argv[1]).write_text(str(child.pid))"
                )
                source = (
                    "import subprocess,sys; "
                    f"middle=subprocess.Popen([sys.executable,'-c',{intermediary!r},{str(pid_path)!r}],"
                    "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); "
                    "middle.wait(timeout=2); "
                    "raise SystemExit(7)"
                )
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "exited 7"
                ):
                    run_xcode_tests.lifecycle_command(
                        args, "late-intermediary", [sys.executable, "-c", source, str(pid_path)]
                    )
                self.assertTrue(pid_path.exists())
                grandchild_pid = int(pid_path.read_text(encoding="utf-8"))
                try:
                    self.assertTrue(self.wait_until_process_exits(grandchild_pid))
                finally:
                    try:
                        os.kill(grandchild_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass

    @unittest.skipUnless(sys.platform.startswith("linux"), "requires Linux subreaper")
    def test_direct_cleanup_reaps_descendant_forked_during_sigterm(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            pid_path = root / "termination-child.pid"
            source = """
                import os, pathlib, signal, subprocess, sys, time
                signal.signal(signal.SIGINT, signal.SIG_IGN)
                def terminate(*_):
                    child = subprocess.Popen(
                        [sys.executable, "-c", "import time; time.sleep(30)"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    pathlib.Path(sys.argv[1]).write_text(str(child.pid))
                    os._exit(7)
                signal.signal(signal.SIGTERM, terminate)
                print("READY", flush=True)
                time.sleep(30)
            """
            command = [sys.executable, "-c", textwrap.dedent(source), str(pid_path)]
            child_pid = self.terminate_ready_direct_job(command, pid_path)
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_direct_pipe_failure_closes_earlier_pipe_and_removes_root(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "spawn"
            acquired: list[int] = []
            failure = OSError("key pipe failed")
            real_pipe = run_xcode_tests.acquire_pipe_descriptors

            def create_root(**_options: object) -> str:
                root.mkdir()
                return str(root)

            def fail_after_first_pipe() -> tuple[
                run_xcode_tests.AcquiredDescriptor,
                run_xcode_tests.AcquiredDescriptor,
            ]:
                if acquired:
                    raise failure
                return recorded_pipe_acquisition(real_pipe, acquired)()

            with mock.patch.object(
                run_xcode_tests.tempfile, "mkdtemp", side_effect=create_root
            ), mock.patch.object(
                run_xcode_tests,
                "acquire_pipe_descriptors",
                side_effect=fail_after_first_pipe,
            ), mock.patch.object(
                run_xcode_tests, "LIBPROC", None
            ):
                with self.assertRaisesRegex(OSError, "key pipe failed") as raised:
                    run_xcode_tests.spawn_direct_job(["target"], None)
            self.assertIs(raised.exception, failure)
            self.assertFalse(root.exists())
            for descriptor in acquired:
                with self.assertRaises(OSError):
                    os.fstat(descriptor)

    def test_direct_setup_preserves_primary_when_abort_cleanup_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "spawn"
            acquired: list[int] = []
            real_pipe = run_xcode_tests.acquire_pipe_descriptors
            process = mock.Mock(spec=subprocess.Popen)
            primary = run_xcode_tests.SimulatorLifecycleError("identity failed")
            cleanup = run_xcode_tests.SimulatorLifecycleError("abort timed out")

            def create_root(**_options: object) -> str:
                root.mkdir()
                return str(root)

            capture_pipe = recorded_pipe_acquisition(real_pipe, acquired)

            with mock.patch.object(
                run_xcode_tests.tempfile, "mkdtemp", side_effect=create_root
            ), mock.patch.object(
                run_xcode_tests,
                "acquire_pipe_descriptors",
                side_effect=capture_pipe,
            ), mock.patch.object(
                run_xcode_tests.os, "write", side_effect=lambda _fd, content: len(content)
            ), mock.patch.object(
                run_xcode_tests.subprocess, "Popen", return_value=process
            ), mock.patch.object(
                run_xcode_tests, "await_direct_identity", side_effect=primary
            ), mock.patch.object(
                run_xcode_tests, "LIBPROC", None
            ), mock.patch.object(
                run_xcode_tests, "abort_direct_spawn", side_effect=cleanup
            ) as abort:
                with self.assertRaises(
                    run_xcode_tests.SimulatorLifecycleError
                ) as raised:
                    run_xcode_tests.spawn_direct_job(["target"], None)
            self.assertIs(raised.exception, primary)
            self.assertEqual(str(primary), "identity failed")
            self.assertIn(
                "direct setup cleanup error: abort timed out",
                exception_evidence(primary),
            )
            abort.assert_called_once_with(process, None)
            self.assertFalse(root.exists())
            for descriptor in acquired:
                with self.assertRaises(OSError):
                    os.fstat(descriptor)

    def assert_spawn_resource_cleanup_preserves_primary(
        self, primary: BaseException
    ) -> None:
        root = Path("/private/tmp/nonexistent-ap13-round41-job")
        channel = run_xcode_tests.DirectChannel(-1, b"key", peer_identity_required=True)
        process = mock.Mock(spec=subprocess.Popen)
        current = darwin_direct_identity(3333, 30, 40)

        def prepare(
            resources: run_xcode_tests.DirectSpawnResources, _command: list[str]
        ) -> run_xcode_tests.PendingDirectJob:
            resources.descriptors = {93, 94}
            return run_xcode_tests.PendingDirectJob(
                root, root / "out", root / "err", process, channel, 93
            )

        def transfer(*_args: object, **_kwargs: object) -> run_xcode_tests.ProcessIdentity:
            channel.wrapper_peer = 92
            channel.wrapper = current
            return current

        cleanup = HostileCleanupSignal("resource-93")
        later_cleanup = HostileCleanupSignal("resource-94")
        calls: list[int] = []

        def close(descriptor: int) -> None:
            calls.append(descriptor)
            if descriptor == 93:
                raise cleanup
            if descriptor == 94:
                raise later_cleanup

        with mock.patch.object(
            run_xcode_tests, "prepare_direct_job", side_effect=prepare
        ), mock.patch.object(
            run_xcode_tests, "await_direct_identity", side_effect=transfer
        ), mock.patch.object(
            run_xcode_tests, "direct_job_marker", return_value="marker"
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
            with self.assertRaises(type(primary)) as raised:
                run_xcode_tests.spawn_direct_job(
                    ["xcodebuild"],
                    time.monotonic() + 1,
                    authenticated=mock.Mock(side_effect=primary),
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(calls, [92, 93, 94])
        self.assertIn("resource-93", exception_evidence(primary))
        self.assertIn("resource-94", exception_evidence(primary))
        self.assert_hostile_formatters_unused(cleanup, later_cleanup)

    def assert_hostile_formatters_unused(
        self, *errors: HostileCleanupSignal
    ) -> None:
        for error in errors:
            self.assertEqual(
                (error.string_calls, error.representation_calls, error.argument_reads),
                (0, 0, 0),
            )

    def assert_hostile_os_formatters_unused(
        self, *errors: HostileFormattingError
    ) -> None:
        for error in errors:
            self.assertEqual(
                (
                    error.string_calls,
                    error.representation_calls,
                    error.argument_reads,
                    error.format_calls,
                ),
                (0, 0, 0, 0),
            )

    def test_safe_os_error_text_preserves_ordinary_filename_message(self) -> None:
        error = OSError(2, "missing", "/tmp/input")
        self.assertEqual(
            run_xcode_tests.safe_exception_text(error),
            "[Errno 2] missing: /tmp/input",
        )

    def test_spawn_resource_cleanup_preserves_custom_baseexception(self) -> None:
        self.assert_spawn_resource_cleanup_preserves_primary(
            DirectSpawnCleanupSignal("spawn primary")
        )

    def test_spawn_resource_cleanup_preserves_keyboard_interrupt(self) -> None:
        self.assert_spawn_resource_cleanup_preserves_primary(
            KeyboardInterrupt("spawn primary")
        )

    def test_spawn_resource_cleanup_preserves_system_exit(self) -> None:
        self.assert_spawn_resource_cleanup_preserves_primary(
            SystemExit("spawn primary")
        )

    def test_spawn_resource_cleanup_preserves_hostile_primary(self) -> None:
        primary = HostileCleanupSignal("spawn primary")
        self.assert_spawn_resource_cleanup_preserves_primary(primary)
        self.assertEqual(
            (primary.string_calls, primary.representation_calls, primary.argument_reads),
            (0, 0, 0),
        )

    def test_spawn_resource_cleanup_attempts_all_owned_resources_once(self) -> None:
        process = mock.Mock(spec=subprocess.Popen)
        root = Path("/private/tmp/nonexistent-ap13-round41-root")
        resources = run_xcode_tests.DirectSpawnResources(
            root=root,
            descriptors={93, 94},
            process=process,
        )
        calls: list[int] = []

        def close(descriptor: int) -> None:
            calls.append(descriptor)
            if descriptor == 93:
                raise DirectSpawnCleanupSignal("resource-93")
            raise SystemExit("resource-94")

        with mock.patch.object(
            run_xcode_tests.os, "close", side_effect=close
        ), mock.patch.object(
            run_xcode_tests,
            "abort_direct_spawn",
            side_effect=KeyboardInterrupt("process cleanup"),
        ) as abort, mock.patch.object(
            run_xcode_tests.shutil,
            "rmtree",
            side_effect=SystemExit("root cleanup"),
        ) as remove:
            errors = run_xcode_tests.cleanup_direct_spawn(resources, None)
            repeated = run_xcode_tests.cleanup_direct_spawn(resources, None)
        self.assertEqual(calls, [93, 94])
        abort.assert_called_once_with(process, None)
        remove.assert_called_once_with(root)
        self.assertEqual(
            errors,
            ["resource-93", "resource-94", "process cleanup", "root cleanup"],
        )
        self.assertEqual(repeated, [])
        self.assertEqual(resources.descriptors, set())
        self.assertIsNone(resources.process)
        self.assertIsNone(resources.root)

    def test_spawn_cleanup_never_formats_hostile_failures(self) -> None:
        process = mock.Mock(spec=subprocess.Popen)
        root = Path("/private/tmp/nonexistent-ap13-round42-root")
        resources = run_xcode_tests.DirectSpawnResources(root, {93, 94}, process)
        failures = [HostileCleanupSignal(label) for label in (
            "descriptor-93", "descriptor-94", "process", "root"
        )]
        calls: list[int] = []

        def close(descriptor: int) -> None:
            calls.append(descriptor)
            raise failures[descriptor - 93]

        with mock.patch.object(
            run_xcode_tests.os, "close", side_effect=close
        ), mock.patch.object(
            run_xcode_tests, "abort_direct_spawn", side_effect=failures[2]
        ), mock.patch.object(
            run_xcode_tests.shutil, "rmtree", side_effect=failures[3]
        ):
            errors = run_xcode_tests.cleanup_direct_spawn(resources, None)
            repeated = run_xcode_tests.cleanup_direct_spawn(resources, None)
        self.assertEqual(calls, [93, 94])
        self.assertEqual(errors, ["descriptor-93", "descriptor-94", "process", "root"])
        self.assertEqual(repeated, [])
        self.assertTrue(all(
            (item.string_calls, item.representation_calls, item.argument_reads)
            == (0, 0, 0) for item in failures
        ))

    def test_owned_descriptor_cleanup_uses_total_diagnostics(self) -> None:
        primary = HostileCleanupSignal("primary")
        cleanup = HostileCleanupSignal("descriptor")
        with mock.patch.object(run_xcode_tests.os, "close", side_effect=cleanup):
            run_xcode_tests.close_owned_direct_descriptor(91, primary, "close failed")
        self.assertIn("close failed: descriptor", exception_evidence(primary))
        self.assertEqual(
            (primary.string_calls, primary.representation_calls, primary.argument_reads),
            (0, 0, 0),
        )
        self.assertEqual(
            (cleanup.string_calls, cleanup.representation_calls, cleanup.argument_reads),
            (0, 0, 0),
        )

    def test_owned_descriptor_cleanup_closes_duplicate_once(self) -> None:
        descriptors = [90, 90, 91]
        closed: list[int] = []
        with mock.patch.object(run_xcode_tests.os, "close", side_effect=closed.append):
            run_xcode_tests.close_owned_direct_descriptors(
                descriptors, None, "close failed"
            )
        self.assertEqual(closed, [90, 91])
        self.assertEqual(descriptors, [])

    def test_gated_target_spawn_owns_process_until_handshake_completes(self) -> None:
        primary = HostileCleanupSignal("accept failed")
        process = mock.Mock(spec=subprocess.Popen)
        closed: list[int] = []

        def acquire_pipe(resources: run_xcode_tests.DirectSpawnResources) -> tuple[int, int]:
            resources.descriptors.update((90, 91))
            return 90, 91

        def acquire_listener(
            resources: run_xcode_tests.DirectSpawnResources, _path: Path
        ) -> int:
            resources.descriptors.add(92)
            return 92

        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests, "acquire_direct_pipe", side_effect=acquire_pipe
        ), mock.patch.object(
            run_xcode_tests, "acquire_direct_listener", side_effect=acquire_listener
        ), mock.patch.object(
            run_xcode_tests.subprocess, "Popen", return_value=process
        ), mock.patch.object(
            run_xcode_tests, "accept_direct_peer", side_effect=primary
        ), mock.patch.object(
            run_xcode_tests.os, "close", side_effect=closed.append
        ), mock.patch.object(run_xcode_tests, "abort_direct_spawn") as abort:
            with self.assertRaises(HostileCleanupSignal) as raised:
                run_xcode_tests.spawn_gated_direct_target(
                    ["target"], mock.Mock(), mock.Mock(), "parent", "wrapper"
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(closed, [90, 91, 92])
        abort.assert_called_once_with(process, None)

    def run_direct_target(
        self,
        command: list[str],
        acknowledgement: bytes = b"1",
        traced_exec: bool = False,
    ) -> tuple[subprocess.CompletedProcess[bytes], list[bytes]]:
        # Run the real target against real rendezvous listeners and a gate
        # pipe. Return the result and what each accepted peer read before EOF.
        sockets: list[socket.socket] = []
        gate_read, gate_write = os.pipe()
        process: subprocess.Popen[bytes] | None = None
        try:
            with tempfile.TemporaryDirectory() as directory:
                paths = [str(Path(directory) / name) for name in ("parent", "wrapper")]
                for path in paths:
                    sockets.append(listening_unix_socket(path))
                process = subprocess.Popen(
                    run_xcode_tests.direct_target_arguments(gate_read, *paths, command),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    pass_fds=(gate_read,),
                )
                peers = [listener.accept()[0] for listener in list(sockets)]
                sockets.extend(peers)
            os.write(gate_write, acknowledgement)
            os.close(gate_write)
            gate_write = -1
            if traced_exec:
                self.continue_traced_direct_target(process)
            stdout, stderr = process.communicate(timeout=BOUNDED_ATOMIC_TEST_SECONDS)
            received = [read_until_eof(peer) for peer in peers]
        finally:
            if process is not None and process.poll() is None:
                process.kill()
                process.communicate()
            for descriptor in (gate_read, gate_write):
                if descriptor >= 0:
                    os.close(descriptor)
            for owned in sockets:
                owned.close()
        result = subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)
        return result, received

    def continue_traced_direct_target(self, process: subprocess.Popen[bytes]) -> None:
        # Darwin targets trace their execs. Each exec, including a framework
        # interpreter's own re-exec, stops until the wrapper continues it.
        if run_xcode_tests.LIBPROC is None:
            return
        stops: list[int] = []
        deadline = time.monotonic() + BOUNDED_ATOMIC_TEST_SECONDS
        while True:
            self.assertLess(time.monotonic(), deadline, "traced direct target did not exit")
            stopped_signal, exited = run_xcode_tests.darwin_direct_target_state(process)
            if exited:
                break
            if stopped_signal is None:
                time.sleep(run_xcode_tests.DESCENDANT_POLL_SECONDS)
                continue
            stops.append(stopped_signal)
            requested = 0 if stopped_signal == signal.SIGTRAP else stopped_signal
            run_xcode_tests.continue_direct_target(process.pid, requested)
        self.assertIn(signal.SIGTRAP, stops)

    def inherited_descriptor_command(self) -> list[str]:
        source = textwrap.dedent(
            """\
            import os, stat
            kinds = []
            for descriptor in range(3, 64):
                try:
                    mode = os.fstat(descriptor).st_mode
                except OSError:
                    continue
                if stat.S_ISSOCK(mode):
                    os.write(descriptor, b"inherited")
                kinds.append("socket" if stat.S_ISSOCK(mode) else "other")
            print(" ".join(kinds))
            """
        )
        return [sys.executable, "-I", "-S", "-c", source]

    def assert_direct_target_execs_with_inherited_peers(self) -> None:
        result, received = self.run_direct_target(
            self.inherited_descriptor_command(), traced_exec=True
        )
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        # Both peers reach the command, and the gate is closed before exec.
        self.assertEqual(result.stdout, b"socket socket\n")
        self.assertEqual(received, [b"inherited", b"inherited"])

    def test_direct_target_does_not_start_the_runner(self) -> None:
        # R54-APB10: a second whole-runner start in every direct job spent the
        # launchctl and lifecycle budgets under load.
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
            run_xcode_tests, "__file__", str(Path(directory) / "missing-runner.py")
        ):
            self.assert_direct_target_execs_with_inherited_peers()

    def test_direct_target_ignores_caller_python_environment(self) -> None:
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(
            os.environ, {"PYTHONHOME": str(Path(directory) / "missing-home")}
        ):
            self.assert_direct_target_execs_with_inherited_peers()
        command = run_xcode_tests.direct_target_arguments(-1, "parent", "wrapper", ["target"])
        self.assertEqual(
            command,
            [
                sys.executable, "-I", "-S", "-c", run_xcode_tests.DIRECT_TARGET_PROGRAM,
                "-1", "parent", "wrapper", "--", "target",
            ],
        )

    def test_direct_target_without_acknowledgement_fails_closed(self) -> None:
        for acknowledgement in (b"", b"0"):
            with self.subTest(acknowledgement=acknowledgement):
                result, received = self.run_direct_target(
                    self.inherited_descriptor_command(), acknowledgement
                )
                self.assertEqual(
                    (result.returncode, result.stdout, result.stderr),
                    (
                        run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE,
                        b"",
                        b"direct target acknowledgement unavailable\n",
                    ),
                )
                # Exit closed both peers, and no command inherited them.
                self.assertEqual(received, [b"", b""])

    def test_direct_target_exec_failure_reports_safe_error_text(self) -> None:
        missing = "/nonexistent-apb10/target"
        result, received = self.run_direct_target([missing])
        self.assertEqual(
            (result.returncode, result.stdout, result.stderr.decode()),
            (
                run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE,
                b"",
                f"[Errno {errno.ENOENT}] No such file or directory\n",
            ),
        )
        self.assertEqual(received, [b"", b""])

    def test_direct_target_rejects_invalid_arguments(self) -> None:
        for arguments in (
            [],
            ["-1", "parent", "wrapper", "--"],
            ["-1", "parent", "wrapper", "target", "command"],
            ["gate", "parent", "wrapper", "--", "target"],
            ["-2", "parent", "wrapper", "--", "target"],
        ):
            with self.subTest(arguments=arguments):
                result = subprocess.run(
                    run_xcode_tests.isolated_child_command(
                        run_xcode_tests.DIRECT_TARGET_PROGRAM, *arguments
                    ),
                    capture_output=True,
                    check=False,
                    timeout=BOUNDED_ATOMIC_TEST_SECONDS,
                )
                self.assertEqual(
                    (result.returncode, result.stdout, result.stderr),
                    (
                        run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE,
                        b"",
                        b"invalid direct-target arguments\n",
                    ),
                )

    def test_direct_child_reports_hostile_operational_error_before_pause(self) -> None:
        primary = HostileFormattingError("spawn failed")
        identity = run_xcode_tests.ProcessIdentity(100, (1, 2))
        payloads: list[dict[str, object]] = []
        with mock.patch.object(
            run_xcode_tests, "connect_direct_peer", return_value=90
        ), mock.patch.object(
            run_xcode_tests, "read_direct_key", return_value=b"k" * 32
        ), mock.patch.object(run_xcode_tests.os, "close"), mock.patch.object(
            run_xcode_tests, "authenticate_direct_wrapper", return_value=identity
        ), mock.patch.object(
            run_xcode_tests, "spawn_gated_direct_target", side_effect=primary
        ), mock.patch.object(
            run_xcode_tests,
            "report_direct_event",
            side_effect=lambda _reporter, payload: payloads.append(payload),
        ), mock.patch.object(
            run_xcode_tests,
            "await_direct_release",
            side_effect=DirectSpawnCleanupSignal("stop release wait"),
        ) as release:
            with self.assertRaises(DirectSpawnCleanupSignal):
                run_xcode_tests.direct_child(
                    70, 71, 72, "wrapper", "parent", "target", 4321, ["command"]
                )
        self.assertEqual(payloads, [{"event": "error", "message": "spawn failed"}])
        release.assert_called_once_with(run_xcode_tests.DirectParentLink(4321, 90))
        self.assertEqual(
            (primary.string_calls, primary.representation_calls,
             primary.argument_reads, primary.format_calls),
            (0, 0, 0, 0),
        )

    def test_listener_bind_primary_survives_hostile_close(self) -> None:
        primary = HostileFormattingError("bind failed")
        cleanup = HostileFormattingError("listener close failed")
        listener = HostileDirectSocket(primary, cleanup)
        with mock.patch.object(run_xcode_tests.socket, "socket", return_value=listener):
            with self.assertRaises(HostileFormattingError) as raised:
                run_xcode_tests.open_direct_listener(Path("/tmp/ap13-listener.sock"))
        self.assertIs(raised.exception, primary)
        self.assertEqual(listener.close_calls, 1)
        self.assertIn("listener close failed", exception_evidence(primary))

    def test_listener_late_setup_primaries_survive_hostile_close(self) -> None:
        for stage in ("listen", "setblocking"):
            with self.subTest(stage=stage):
                primary = HostileFormattingError(f"{stage} failed")
                cleanup = HostileFormattingError("listener close failed")
                listener = mock.Mock()
                getattr(listener, stage).side_effect = primary
                listener.close.side_effect = cleanup
                with mock.patch.object(
                    run_xcode_tests.socket, "socket", return_value=listener
                ):
                    with self.assertRaises(HostileFormattingError) as raised:
                        run_xcode_tests.open_direct_listener(Path("/tmp/listener.sock"))
                self.assertIs(raised.exception, primary)
                listener.close.assert_called_once_with()
                self.assertIn("listener close failed", exception_evidence(primary))
                self.assert_hostile_os_formatters_unused(primary, cleanup)

    def test_listener_duplicate_primary_survives_hostile_close(self) -> None:
        primary = HostileFormattingError("listener duplicate failed")
        cleanup = HostileFormattingError("listener close failed")
        listener = mock.Mock()
        listener.fileno.return_value = 70
        listener.close.side_effect = cleanup
        resources = run_xcode_tests.DirectSpawnResources()
        with mock.patch.object(
            run_xcode_tests, "open_direct_listener", return_value=listener
        ), mock.patch.object(
            run_xcode_tests, "acquire_duplicate_descriptor", side_effect=primary
        ):
            with self.assertRaises(HostileFormattingError) as raised:
                run_xcode_tests.acquire_direct_listener(
                    resources, Path("/tmp/listener.sock")
                )
        self.assertIs(raised.exception, primary)
        listener.close.assert_called_once_with()
        self.assertEqual(resources.descriptors, set())
        self.assertIn("listener close failed", exception_evidence(primary))
        self.assert_hostile_os_formatters_unused(primary, cleanup)

    def test_peer_connect_primary_survives_hostile_close(self) -> None:
        primary = HostileFormattingError("connect failed")
        cleanup = HostileFormattingError("peer close failed")
        peer = HostileDirectSocket(primary, cleanup)
        with mock.patch.object(run_xcode_tests.socket, "socket", return_value=peer):
            with self.assertRaises(HostileFormattingError) as raised:
                run_xcode_tests.connect_direct_peer(Path("/tmp/ap13-peer.sock"))
        self.assertIs(raised.exception, primary)
        self.assertEqual(peer.close_calls, 1)
        self.assertIn("peer close failed", exception_evidence(primary))

    def test_peer_duplicate_primary_survives_hostile_close(self) -> None:
        primary = HostileFormattingError("peer duplicate failed")
        cleanup = HostileFormattingError("peer close failed")
        peer = mock.Mock()
        peer.fileno.return_value = 70
        peer.close.side_effect = cleanup
        with mock.patch.object(
            run_xcode_tests.socket, "socket", return_value=peer
        ), mock.patch.object(
            run_xcode_tests, "acquire_duplicate_descriptor", side_effect=primary
        ):
            with self.assertRaises(HostileFormattingError) as raised:
                run_xcode_tests.connect_direct_peer(Path("/tmp/peer.sock"))
        self.assertIs(raised.exception, primary)
        peer.connect.assert_called_once_with("/tmp/peer.sock")
        peer.close.assert_called_once_with()
        self.assertIn("peer close failed", exception_evidence(primary))
        self.assert_hostile_os_formatters_unused(primary, cleanup)

    def test_accept_primary_survives_duplicate_listener_close_failure(self) -> None:
        primary = HostileCleanupSignal("accept failed")
        cleanup = HostileCleanupSignal("listener close failed")
        listener = mock.Mock()
        listener.accept.side_effect = primary
        listener.close.side_effect = cleanup
        with mock.patch.object(
            run_xcode_tests.select, "select", return_value=([70], [], [])
        ), mock.patch.object(
            run_xcode_tests, "duplicate_direct_socket", return_value=listener
        ):
            with self.assertRaises(HostileCleanupSignal) as raised:
                run_xcode_tests.accept_direct_peer(70, time.monotonic() + 1)
        self.assertIs(raised.exception, primary)
        listener.close.assert_called_once_with()
        self.assertIn("listener close failed", exception_evidence(primary))
        self.assert_hostile_formatters_unused(primary, cleanup)

    def test_listener_close_primary_attempts_accepted_peer_cleanup(self) -> None:
        primary = HostileCleanupSignal("listener close failed")
        peer_cleanup = HostileCleanupSignal("peer close failed")
        peer = mock.Mock()
        peer.close.side_effect = peer_cleanup
        listener = mock.Mock()
        listener.accept.return_value = (peer, None)
        listener.close.side_effect = primary
        with mock.patch.object(
            run_xcode_tests.select, "select", return_value=([70], [], [])
        ), mock.patch.object(
            run_xcode_tests, "duplicate_direct_socket", return_value=listener
        ):
            with self.assertRaises(HostileCleanupSignal) as raised:
                run_xcode_tests.accept_direct_peer(70, time.monotonic() + 1)
        self.assertIs(raised.exception, primary)
        peer.close.assert_called_once_with()
        listener.close.assert_called_once_with()
        self.assertIn("peer close failed", exception_evidence(primary))
        self.assert_hostile_formatters_unused(primary, peer_cleanup)

    def test_accept_transfers_peer_after_duplicate_listener_close(self) -> None:
        peer = mock.Mock()
        listener = mock.Mock()
        listener.accept.return_value = (peer, None)
        with mock.patch.object(
            run_xcode_tests.select, "select", return_value=([70], [], [])
        ), mock.patch.object(
            run_xcode_tests, "duplicate_direct_socket", return_value=listener
        ):
            accepted = run_xcode_tests.accept_direct_peer(70, time.monotonic() + 1)
        self.assertIs(accepted, peer)
        listener.close.assert_called_once_with()
        peer.close.assert_not_called()

    def test_direct_peer_closed_preserves_primary_over_duplicate_close_failure(self) -> None:
        primary = HostileCleanupSignal("peer read failed")
        cleanup = HostileCleanupSignal("peer close failed")
        peer = mock.Mock()
        peer.recv.side_effect = primary
        peer.close.side_effect = cleanup
        with mock.patch.object(
            run_xcode_tests, "duplicate_direct_socket", return_value=peer
        ):
            with self.assertRaises(HostileCleanupSignal) as raised:
                run_xcode_tests.direct_peer_closed(92)
        self.assertIs(raised.exception, primary)
        peer.close.assert_called_once_with()
        self.assertIn("peer close failed", exception_evidence(primary))
        self.assert_hostile_formatters_unused(primary, cleanup)

    def test_direct_peer_closed_raises_cleanup_only_failure_exactly(self) -> None:
        cleanup = HostileCleanupSignal("peer close failed")
        peer = mock.Mock()
        peer.recv.return_value = b""
        peer.close.side_effect = cleanup
        with mock.patch.object(
            run_xcode_tests, "duplicate_direct_socket", return_value=peer
        ):
            with self.assertRaises(HostileCleanupSignal) as raised:
                run_xcode_tests.direct_peer_closed(92)
        self.assertIs(raised.exception, cleanup)
        peer.close.assert_called_once_with()
        self.assert_hostile_formatters_unused(cleanup)

    def test_audit_probe_preserves_borrowed_descriptor_on_detach_interrupt(self) -> None:
        local, remote = socket.socketpair()
        descriptor = local.fileno()
        borrowed = HostileDetachSocket(fileno=descriptor)
        try:
            with mock.patch.object(
                run_xcode_tests.socket, "socket", return_value=borrowed
            ):
                self.assertIsNone(
                    run_xcode_tests.darwin_peer_audit_token(descriptor, os.getpid())
                )
            del borrowed
            gc.collect()
            os.fstat(descriptor)
        finally:
            remote.close()
            try:
                local.close()
            except OSError:
                pass

    def test_peer_observer_preserves_borrowed_descriptor_on_detach_interrupt(self) -> None:
        local, remote = socket.socketpair()
        descriptor = local.fileno()
        borrowed = HostileDetachSocket(fileno=descriptor)
        local.setblocking(False)
        try:
            with mock.patch.object(
                run_xcode_tests.socket, "socket", return_value=borrowed
            ):
                with self.assertRaises(HostileCleanupSignal):
                    run_xcode_tests.direct_peer_closed(descriptor)
            del borrowed
            gc.collect()
            os.fstat(descriptor)
        finally:
            remote.close()
            try:
                local.close()
            except OSError:
                pass

    def test_accept_preserves_borrowed_listener_on_detach_interrupt(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "accept.sock"
            listener = SYSTEM_SOCKET_TYPE(socket.AF_UNIX, socket.SOCK_STREAM)
            client = SYSTEM_SOCKET_TYPE(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(path))
            listener.listen(1)
            descriptor = listener.fileno()
            borrowed = HostileDetachSocket(fileno=descriptor)
            client.connect(str(path))
            try:
                with mock.patch.object(
                    run_xcode_tests.socket, "socket", return_value=borrowed
                ):
                    with self.assertRaises(HostileCleanupSignal):
                        run_xcode_tests.accept_direct_peer(
                            descriptor, time.monotonic() + 1
                        )
                del borrowed
                gc.collect()
                os.fstat(descriptor)
            finally:
                client.close()
                try:
                    listener.close()
                except OSError:
                    pass

    def test_abort_direct_spawn_attempts_kill_and_reap_after_hostile_poll(self) -> None:
        primary = HostileCleanupSignal("poll failed")
        kill_error = HostileCleanupSignal("kill failed")
        reap_error = HostileCleanupSignal("reap failed")
        process = mock.Mock(spec=subprocess.Popen)
        process.poll.side_effect = primary
        process.kill.side_effect = kill_error
        process.wait.side_effect = reap_error
        with self.assertRaises(HostileCleanupSignal) as raised:
            run_xcode_tests.abort_direct_spawn(process, None)
        self.assertIs(raised.exception, primary)
        process.kill.assert_called_once_with()
        process.wait.assert_called_once()
        self.assertIn("kill failed", exception_evidence(primary))
        self.assertIn("reap failed", exception_evidence(primary))
        self.assert_hostile_formatters_unused(primary, kill_error, reap_error)

    def assert_transferred_wrapper_peer_cleanup(
        self, primary: BaseException
    ) -> None:
        root = Path("/private/tmp/nonexistent-ap13-round40-job")
        channel = run_xcode_tests.DirectChannel(
            -1, b"key", peer_identity_required=True
        )
        process = mock.Mock(spec=subprocess.Popen)
        current = darwin_direct_identity(3333, 30, 40)
        pending = run_xcode_tests.PendingDirectJob(
            root, root / "out", root / "err", process, channel, 93
        )

        def transfer(
            *_args: object, **_kwargs: object
        ) -> run_xcode_tests.ProcessIdentity:
            channel.wrapper_peer = 92
            channel.wrapper_listener = -1
            channel.wrapper = current
            return current

        with mock.patch.object(
            run_xcode_tests, "prepare_direct_job", return_value=pending
        ), mock.patch.object(
            run_xcode_tests, "await_direct_identity", side_effect=transfer
        ), mock.patch.object(
            run_xcode_tests, "direct_job_marker", return_value="marker"
        ), mock.patch.object(
            run_xcode_tests, "cleanup_direct_spawn", return_value=[]
        ) as cleanup_spawn, mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaises(type(primary)) as raised:
                run_xcode_tests.spawn_direct_job(
                    ["xcodebuild"],
                    time.monotonic() + 1,
                    authenticated=mock.Mock(side_effect=primary),
                )
        self.assertIs(raised.exception, primary)
        cleanup_spawn.assert_called_once()
        close.assert_called_once_with(92)
        run_xcode_tests.close_direct_channel(channel)
        close.assert_called_once_with(92)

    def test_transferred_wrapper_peer_closes_on_keyboard_interrupt(self) -> None:
        self.assert_transferred_wrapper_peer_cleanup(KeyboardInterrupt("wrapper"))

    def test_transferred_wrapper_peer_closes_on_system_exit(self) -> None:
        self.assert_transferred_wrapper_peer_cleanup(SystemExit("wrapper"))

    def test_abort_direct_spawn_zero_budget_uses_bounded_reap(self) -> None:
        process = mock.Mock(spec=subprocess.Popen)
        process.poll.return_value = None
        process.wait.return_value = -signal.SIGKILL
        with mock.patch.object(run_xcode_tests.threading, "Thread") as thread:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "direct wrapper setup cleanup deadline expired",
            ):
                run_xcode_tests.abort_direct_spawn(process, time.monotonic() - 1)
        process.kill.assert_called_once_with()
        process.wait.assert_called_once()
        timeout = process.wait.call_args.kwargs["timeout"]
        self.assertGreater(timeout, 0)
        self.assertLessEqual(timeout, run_xcode_tests.DIRECT_WRAPPER_REAP_SECONDS)
        thread.assert_not_called()

    def test_reap_direct_wrapper_zero_budget_uses_bounded_reap(self) -> None:
        job = direct_job(Path("/tmp/unused-direct-job"))
        job.process.wait.return_value = 0
        with mock.patch.object(run_xcode_tests.threading, "Thread") as thread:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "direct wrapper reap deadline expired",
            ):
                run_xcode_tests.reap_direct_wrapper(job, time.monotonic() - 1)
        job.process.wait.assert_called_once()
        timeout = job.process.wait.call_args.kwargs["timeout"]
        self.assertGreater(timeout, 0)
        self.assertLessEqual(timeout, run_xcode_tests.DIRECT_WRAPPER_REAP_SECONDS)
        thread.assert_not_called()

    def test_direct_cleanup_reserves_wrapper_reap_budget(self) -> None:
        job = direct_job(Path("/tmp/unused-direct-job"))
        with mock.patch.object(
            run_xcode_tests, "cleanup_deadline", return_value=10.0
        ) as cap, mock.patch.object(
            run_xcode_tests, "drain_direct_job"
        ) as drain, mock.patch.object(
            run_xcode_tests, "force_direct_wrapper_exit"
        ) as force, mock.patch.object(
            run_xcode_tests, "reap_direct_wrapper"
        ) as reap, mock.patch.object(run_xcode_tests, "close_direct_channel"):
            run_xcode_tests.cleanup_direct_job(job, None, False)
        cap.assert_called_once_with(None, run_xcode_tests.DIRECT_IDENTITY_READ_SECONDS)
        observation_by = 10.0 - run_xcode_tests.DIRECT_WRAPPER_REAP_SECONDS
        self.assertEqual(drain.call_args.args[:2], (job, observation_by))
        force.assert_called_once_with(job, 10.0)
        reap.assert_called_once_with(job, 10.0)

    def test_darwin_direct_spawn_enters_direct_protocol(self) -> None:
        failure = OSError("root unavailable")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests.tempfile, "mkdtemp", side_effect=failure
        ) as create_root:
            with self.assertRaisesRegex(OSError, "root unavailable") as raised:
                run_xcode_tests.spawn_direct_job(["target"], None)
        self.assertIs(raised.exception, failure)
        create_root.assert_called_once_with(prefix="pomodorough-xcode-lifecycle-")

    def test_descendant_forked_during_sigterm_is_cleaned(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            pid_path = root / "termination-child.pid"
            source = """
                import os
                import pathlib
                import signal
                import subprocess
                import sys
                import time

                signal.signal(signal.SIGINT, signal.SIG_IGN)
                if hasattr(signal, "SIGINFO"):
                    signal.signal(signal.SIGINFO, signal.SIG_IGN)

                def terminate(*_):
                    child = subprocess.Popen(
                        [sys.executable, "-c", "import time; time.sleep(30)"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    pathlib.Path(sys.argv[1]).write_text(str(child.pid))
                    os._exit(7)

                signal.signal(signal.SIGTERM, terminate)
                print("READY", flush=True)
                time.sleep(30)
            """
            command = [sys.executable, "-c", textwrap.dedent(source), str(pid_path)]
            child_pid = self.terminate_ready_contained_job(command, pid_path)
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_launchd_cleanup_has_no_fixed_process_count_cap(self) -> None:
        size_queries = iter([1024, 1500])
        capacities = []

        def list_all_pids(buffer: object, size: int) -> int:
            if buffer is None:
                return next(size_queries)
            capacity = size // ctypes.sizeof(ctypes.c_int)
            capacities.append(capacity)
            count = min(capacity, 1500)
            for index in range(count):
                buffer[index] = index + 1  # type: ignore[index]
            return count

        library = mock.Mock()
        library.proc_listallpids.side_effect = list_all_pids
        with mock.patch.object(run_xcode_tests, "LIBPROC", library):
            process_ids = run_xcode_tests.all_process_ids(time.monotonic() + 1)
        self.assertEqual(capacities, [1024, 2048])
        self.assertEqual(process_ids, list(range(1, 1501)))

    def test_direct_channel_frame_flood_is_bounded_without_losing_status(self) -> None:
        read_descriptor, write_descriptor = os.pipe()
        os.set_blocking(read_descriptor, False)
        channel = run_xcode_tests.DirectChannel(read_descriptor, b"authenticated")
        identities = [
            run_xcode_tests.ProcessIdentity(pid, (pid, 1))
            for pid in range(100, 228)
        ]
        payloads = [
            {"event": "wrapper", "identity": run_xcode_tests.identity_payload(identities[0])},
            {"event": "target", "identity": run_xcode_tests.identity_payload(identities[1])},
            *(
                {"event": "descendant", "identity": run_xcode_tests.identity_payload(identity)}
                for identity in identities[2:]
            ),
            {"event": "status", "returncode": 0},
        ]
        channel.buffer = b"".join(
            direct_frame(channel.key, sequence, payload)
            for sequence, payload in enumerate(payloads, 1)
        )
        try:
            run_xcode_tests.pump_direct_channel(channel, time.monotonic() + 1)
            self.assertIsNone(channel.returncode)
            self.assertEqual(channel.sequence, run_xcode_tests.DIRECT_CHANNEL_WORK_PER_PUMP)
            run_xcode_tests.pump_direct_channel(channel, time.monotonic() + 1)
            self.assertEqual(channel.returncode, 0)
        finally:
            os.close(write_descriptor)
            run_xcode_tests.close_direct_channel(channel)

    def test_darwin_monitor_reports_exec_identity_before_reaping_status(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        pre_exec = darwin_direct_identity(900, 10, 7100837)
        post_exec = darwin_direct_identity(900, 10, 7100840)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = post_exec.pid
        trace: list[str] = []
        process.poll.side_effect = lambda: trace.append("poll") or 7

        def record_event(
            _reporter: run_xcode_tests.DirectReporter, payload: dict[str, object]
        ) -> None:
            trace.append(str(payload["event"]))

        reporter = run_xcode_tests.DirectReporter(91, b"key")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "stable_darwin_peer_identity",
            return_value=post_exec,
        ), mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=set
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event", side_effect=record_event
        ), mock.patch.object(
            run_xcode_tests,
            "darwin_direct_target_state",
            side_effect=[(signal.SIGTRAP, False), (None, True)],
        ), mock.patch.object(
            run_xcode_tests,
            "continue_direct_target",
            side_effect=lambda _pid, _signal: trace.append("continue"),
        ) as resume, mock.patch.object(
            run_xcode_tests, "reap_direct_orphans"
        ), mock.patch.object(
            run_xcode_tests.time,
            "sleep",
            side_effect=[None, RuntimeError("stop monitor")],
        ):
            with self.assertRaisesRegex(RuntimeError, "stop monitor"):
                run_xcode_tests.monitor_direct_command(
                    process, wrapper, reporter, pre_exec, None, 92, live_parent_link(self)
                )
        self.assertEqual(trace, ["target-exec", "continue", "poll", "status"])
        resume.assert_called_once_with(process.pid, 0)

    def test_darwin_monitor_reports_marked_descendant_before_status(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        target = darwin_direct_identity(900, 10, 7100840)
        descendant = darwin_direct_identity(901, 11, 7100841)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        trace: list[str] = []
        process.poll.side_effect = lambda: trace.append("poll") or 0

        def record_event(
            _reporter: run_xcode_tests.DirectReporter, payload: dict[str, object]
        ) -> None:
            trace.append(str(payload["event"]))

        reporter = run_xcode_tests.DirectReporter(91, b"key")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "observe_darwin_target_state",
            return_value=(target, True, True),
        ), mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=set
        ), mock.patch.object(
            run_xcode_tests,
            "inspect_marked_darwin_processes",
            return_value={descendant},
        ) as inspect, mock.patch.object(
            run_xcode_tests, "report_direct_event", side_effect=record_event
        ), mock.patch.object(
            run_xcode_tests, "reap_direct_orphans"
        ), mock.patch.object(
            run_xcode_tests.time, "sleep", side_effect=RuntimeError("stop monitor")
        ):
            with self.assertRaisesRegex(RuntimeError, "stop monitor"):
                run_xcode_tests.monitor_direct_command(
                    process, wrapper, reporter, target, "marker", 92, live_parent_link(self)
                )
        self.assertEqual(trace, ["descendant", "poll", "status"])
        self.assertGreater(inspect.call_args.args[1], 0)

    def test_darwin_monitor_reports_partial_marker_census_before_timeout(self) -> None:
        # Round-52: marker census timeout must not fail command start. The
        # full-system libproc scan can stall under load while readiness probes
        # contain nothing of ours; keep ppid-chain plus partial hits and still
        # send status instead of converting load into false 127.
        wrapper = darwin_direct_identity(800, 8, 7000000)
        target = darwin_direct_identity(900, 10, 7100840)
        descendant = darwin_direct_identity(901, 11, 7100841)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        trace: list[str] = []
        process.poll.side_effect = lambda: trace.append("poll") or 0

        def partial_census(
            _marker: str,
            _deadline: float,
            observed: set[run_xcode_tests.ProcessIdentity],
        ) -> set[run_xcode_tests.ProcessIdentity]:
            observed.add(descendant)
            raise run_xcode_tests.OperationDeadlineExpired("marker census expired")

        reporter = run_xcode_tests.DirectReporter(91, b"key")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "observe_darwin_target_state",
            return_value=(target, True, True),
        ), mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=set
        ), mock.patch.object(
            run_xcode_tests, "inspect_marked_darwin_processes", side_effect=partial_census
        ), mock.patch.object(
            run_xcode_tests,
            "report_direct_event",
            side_effect=lambda _reporter, payload: trace.append(str(payload["event"])),
        ), mock.patch.object(
            run_xcode_tests, "reap_direct_orphans"
        ), mock.patch.object(
            run_xcode_tests.time, "sleep", side_effect=RuntimeError("stop monitor")
        ):
            with self.assertRaisesRegex(RuntimeError, "stop monitor"):
                run_xcode_tests.monitor_direct_command(
                    process, wrapper, reporter, target, "marker", 92, live_parent_link(self)
                )
        self.assertEqual(trace, ["descendant", "poll", "status"])
        process.poll.assert_called()

    def test_marker_census_timeout_returns_partial_then_sweeps(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        chained = darwin_direct_identity(901, 11, 7100841)
        swept = darwin_direct_identity(902, 12, 7100842)
        events: list[int] = []
        reporter = run_xcode_tests.DirectReporter(91, b"key")

        def record(_reporter: object, payload: dict[str, object]) -> None:
            identity = payload["identity"]
            assert isinstance(identity, dict)
            events.append(int(identity["pid"]))

        def timeout_census(
            _marker: str, _deadline: float,
            marked: set[run_xcode_tests.ProcessIdentity],
        ) -> set[run_xcode_tests.ProcessIdentity]:
            marked.add(chained)
            raise run_xcode_tests.OperationDeadlineExpired("marker census expired")

        with mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=set
        ), mock.patch.object(
            run_xcode_tests, "inspect_marked_darwin_processes", side_effect=timeout_census
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event", side_effect=record
        ):
            updated = run_xcode_tests.report_observed_direct_descendants(
                {wrapper}, True, "marker", reporter
            )
        self.assertEqual(updated, {wrapper, chained})
        self.assertEqual(events, [chained.pid])
        events.clear()
        with mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=set
        ), mock.patch.object(
            run_xcode_tests, "inspect_marked_darwin_processes", return_value={swept}
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event", side_effect=record
        ):
            swept_updated = run_xcode_tests.report_observed_direct_descendants(
                updated, True, "marker", reporter
            )
        self.assertEqual(swept_updated, {wrapper, chained, swept})
        self.assertEqual(events, [swept.pid])

    def test_marker_census_interrupt_still_fails_closed(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        chained = darwin_direct_identity(901, 11, 7100841)
        reporter = run_xcode_tests.DirectReporter(91, b"key")
        with mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", return_value={wrapper, chained}
        ), mock.patch.object(
            run_xcode_tests,
            "inspect_marked_darwin_processes",
            side_effect=KeyboardInterrupt("census interrupted"),
        ), mock.patch.object(run_xcode_tests, "report_direct_event") as report:
            with self.assertRaises(KeyboardInterrupt):
                run_xcode_tests.report_observed_direct_descendants(
                    {wrapper}, True, "marker", reporter
                )
        report.assert_called_once_with(mock.ANY, mock.ANY)

    def test_spawn_gated_target_uses_wrapper_handshake_budget(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        target = darwin_direct_identity(900, 10, 7100840)
        deadlines: list[float] = []
        process = mock.Mock(spec=subprocess.Popen)
        peer = mock.Mock()
        peer.fileno.return_value = 93

        def fake_accept(_listener: int, deadline: float) -> object:
            deadlines.append(deadline)
            return peer

        def fake_listener(
            resources: run_xcode_tests.DirectSpawnResources, _path: object
        ) -> int:
            resources.descriptors.add(92)
            return 92

        def fake_identity(
            _process: object, _wrapper: object, _descriptor: int, deadline: float
        ) -> run_xcode_tests.ProcessIdentity:
            deadlines.append(deadline)
            return target

        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests.time, "monotonic", return_value=1000.0
        ), mock.patch.object(
            run_xcode_tests, "acquire_direct_listener", side_effect=fake_listener
        ), mock.patch.object(
            run_xcode_tests.subprocess, "Popen", return_value=process
        ), mock.patch.object(
            run_xcode_tests, "accept_direct_peer", side_effect=fake_accept
        ), mock.patch.object(
            run_xcode_tests, "direct_target_identity", side_effect=fake_identity
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ), mock.patch.object(run_xcode_tests.os, "close"):
            observed_process, observed_identity, _peer = (
                run_xcode_tests.spawn_gated_direct_target(
                    ["target"], wrapper, mock.Mock(), "parent", "wrapper"
                )
            )
        self.assertIs(observed_process, process)
        self.assertEqual(observed_identity, target)
        expected = 1000.0 + run_xcode_tests.DIRECT_WRAPPER_HANDSHAKE_SECONDS
        self.assertEqual(deadlines, [expected, expected])
        slow_host_rendezvous = 10.0
        self.assertGreater(slow_host_rendezvous, run_xcode_tests.CONTAINMENT_HANDSHAKE_SECONDS)
        self.assertLess(slow_host_rendezvous, run_xcode_tests.DIRECT_WRAPPER_HANDSHAKE_SECONDS)

    def test_darwin_monitor_rejects_exited_target_when_identity_disappears(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        pre_exec = darwin_direct_identity(900, 10, 7100837)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = pre_exec.pid
        reporter = run_xcode_tests.DirectReporter(91, b"key")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=None
        ) as identity, mock.patch.object(
            run_xcode_tests, "observe_direct_descendants"
        ) as observe, mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ) as report, mock.patch.object(
            run_xcode_tests, "darwin_direct_target_state", return_value=(None, True)
        ), mock.patch.object(
            run_xcode_tests, "continue_direct_target"
        ) as resume, mock.patch.object(
            run_xcode_tests, "reap_direct_orphans"
        ) as reap:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "exited direct target identity unavailable",
            ):
                run_xcode_tests.monitor_direct_command(
                    process, wrapper, reporter, pre_exec, None, 92, live_parent_link(self)
                )
        identity.assert_called_once_with(92, process.pid)
        process.poll.assert_not_called()
        observe.assert_not_called()
        report.assert_not_called()
        resume.assert_not_called()
        reap.assert_not_called()

    def test_direct_target_monitor_error_closes_peer_once(self) -> None:
        primary = RuntimeError("monitor failed")
        with mock.patch.object(run_xcode_tests.signal, "signal"), mock.patch.object(
            run_xcode_tests, "monitor_direct_command", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaises(RuntimeError) as raised:
                run_xcode_tests.run_gated_direct_target(
                    mock.Mock(spec=subprocess.Popen),
                    darwin_direct_identity(800, 8, 70),
                    run_xcode_tests.DirectReporter(91, b"key"),
                    darwin_direct_identity(900, 9, 80),
                    None,
                    92,
                    run_xcode_tests.DirectParentLink(os.getpid(), 93),
                )
        self.assertIs(raised.exception, primary)
        close.assert_called_once_with(92)

    def test_direct_target_interrupt_preserves_primary_when_close_interrupts(self) -> None:
        primary = KeyboardInterrupt("monitor interrupted")
        cleanup = SystemExit("peer close interrupted")
        with mock.patch.object(run_xcode_tests.signal, "signal"), mock.patch.object(
            run_xcode_tests, "monitor_direct_command", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=cleanup) as close:
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.run_gated_direct_target(
                    mock.Mock(spec=subprocess.Popen),
                    darwin_direct_identity(800, 8, 70),
                    run_xcode_tests.DirectReporter(91, b"key"),
                    darwin_direct_identity(900, 9, 80),
                    None,
                    92,
                    run_xcode_tests.DirectParentLink(os.getpid(), 93),
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary).splitlines()[0], "monitor interrupted")
        self.assertIn(
            "peer close failed: peer close interrupted", exception_evidence(primary)
        )
        close.assert_called_once_with(92)

    def test_direct_target_close_interrupt_surfaces_after_success(self) -> None:
        cleanup = SystemExit("peer close interrupted")
        with mock.patch.object(run_xcode_tests.signal, "signal"), mock.patch.object(
            run_xcode_tests, "monitor_direct_command"
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=cleanup) as close:
            with self.assertRaises(SystemExit) as raised:
                run_xcode_tests.run_gated_direct_target(
                    mock.Mock(spec=subprocess.Popen),
                    darwin_direct_identity(800, 8, 70),
                    run_xcode_tests.DirectReporter(91, b"key"),
                    darwin_direct_identity(900, 9, 80),
                    None,
                    92,
                    run_xcode_tests.DirectParentLink(os.getpid(), 93),
                )
        self.assertIs(raised.exception, cleanup)
        close.assert_called_once_with(92)

    def test_gated_direct_target_keeps_sigterm_fatal(self) -> None:
        parent = run_xcode_tests.DirectParentLink(os.getpid(), 93)
        with mock.patch.object(run_xcode_tests.signal, "signal") as install, mock.patch.object(
            run_xcode_tests, "monitor_direct_command"
        ) as monitor, mock.patch.object(run_xcode_tests.os, "close"):
            run_xcode_tests.run_gated_direct_target(
                mock.Mock(spec=subprocess.Popen),
                darwin_direct_identity(800, 8, 70),
                run_xcode_tests.DirectReporter(91, b"key"),
                darwin_direct_identity(900, 9, 80),
                None,
                92,
                parent,
            )
        ignored = {call.args[0] for call in install.call_args_list}
        self.assertIn(signal.SIGINT, ignored)
        self.assertNotIn(signal.SIGTERM, ignored)
        self.assertIs(monitor.call_args.args[-1], parent)

    def test_direct_parent_release_tracks_parent_pid_and_control_socket(self) -> None:
        runner_end, wrapper_end = socket.socketpair()
        try:
            link = run_xcode_tests.DirectParentLink(os.getppid(), wrapper_end.fileno())
            self.assertFalse(run_xcode_tests.direct_parent_released(link))
            reparented = run_xcode_tests.DirectParentLink(os.getpid(), wrapper_end.fileno())
            self.assertTrue(run_xcode_tests.direct_parent_released(reparented))
            unconnected = run_xcode_tests.DirectParentLink(os.getppid(), -1)
            self.assertTrue(run_xcode_tests.direct_parent_released(unconnected))
            runner_end.close()
            self.assertTrue(run_xcode_tests.direct_parent_released(link))
        finally:
            runner_end.close()
            wrapper_end.close()

    def test_released_monitor_kills_target_group_and_observed_descendants(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(900, 9, 80)
        descendant = darwin_direct_identity(901, 10, 81)
        runner_end, wrapper_end = socket.socketpair()
        runner_end.close()
        for returncode, group_kills in ((None, [mock.call(900, signal.SIGKILL)]), (0, [])):
            with self.subTest(returncode=returncode):
                process = mock.Mock(spec=subprocess.Popen)
                process.pid = target.pid
                process.returncode = returncode
                process.poll.return_value = None
                with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
                    run_xcode_tests,
                    "observe_direct_descendants",
                    side_effect=lambda observed: observed | {descendant},
                ), mock.patch.object(
                    run_xcode_tests, "report_direct_event"
                ), mock.patch.object(
                    run_xcode_tests.os, "killpg"
                ) as killpg, mock.patch.object(
                    run_xcode_tests, "signal_direct_identity"
                ) as kill_identity, mock.patch.object(
                    run_xcode_tests.time, "sleep", side_effect=AssertionError("kept polling")
                ):
                    run_xcode_tests.monitor_direct_command(
                        process,
                        wrapper,
                        run_xcode_tests.DirectReporter(91, b"key"),
                        target,
                        None,
                        -1,
                        run_xcode_tests.DirectParentLink(os.getppid(), wrapper_end.fileno()),
                    )
                self.assertEqual(killpg.call_args_list, group_kills)
                killed = {call.args[:2] for call in kill_identity.call_args_list}
                self.assertEqual(
                    killed, {(target, signal.SIGKILL), (descendant, signal.SIGKILL)}
                )
        wrapper_end.close()

    def test_released_monitor_stops_target_when_event_pipe_breaks_first(self) -> None:
        # R54-APB01: a runner killed between polls surfaces as a failed report
        # write. The recount must also catch the descendant that write dropped.
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(900, 9, 80)
        found = darwin_direct_identity(902, 11, 82)
        runner_end, wrapper_end = socket.socketpair()
        self.addCleanup(runner_end.close)
        self.addCleanup(wrapper_end.close)
        for released in (False, True):
            with self.subTest(released=released):
                if released:
                    runner_end.close()
                process = mock.Mock(spec=subprocess.Popen)
                process.pid = target.pid
                process.returncode = None
                process.poll.return_value = None
                with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
                    run_xcode_tests,
                    "observe_direct_descendants",
                    side_effect=lambda observed: observed | {found},
                ), mock.patch.object(
                    run_xcode_tests,
                    "report_direct_event",
                    side_effect=BrokenPipeError(errno.EPIPE, "Broken pipe"),
                ), mock.patch.object(
                    run_xcode_tests.os, "killpg"
                ) as killpg, mock.patch.object(
                    run_xcode_tests, "signal_direct_identity"
                ) as kill_identity, self.assertRaises(BrokenPipeError):
                    run_xcode_tests.monitor_direct_command(
                        process,
                        wrapper,
                        run_xcode_tests.DirectReporter(91, b"key"),
                        target,
                        None,
                        -1,
                        run_xcode_tests.DirectParentLink(os.getppid(), wrapper_end.fileno()),
                    )
                killed = {call.args[:2] for call in kill_identity.call_args_list}
                if released:
                    self.assertEqual(killpg.call_args_list, [mock.call(900, signal.SIGKILL)])
                    self.assertEqual(
                        killed, {(target, signal.SIGKILL), (found, signal.SIGKILL)}
                    )
                else:
                    self.assertEqual(killpg.call_args_list, [])
                    self.assertEqual(killed, set())

    def test_released_monitor_kills_descendant_seen_only_while_polling(self) -> None:
        # A double-forked daemon reparents away from the dead target, so the
        # stop recount cannot find it again. Only the set the poll loop
        # accumulated still names it.
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(900, 9, 80)
        daemon = darwin_direct_identity(903, 12, 83)
        runner_end, wrapper_end = socket.socketpair()
        runner_end.close()
        self.addCleanup(wrapper_end.close)
        censuses: list[set[run_xcode_tests.ProcessIdentity]] = []

        def census(
            observed: set[run_xcode_tests.ProcessIdentity],
        ) -> set[run_xcode_tests.ProcessIdentity]:
            censuses.append(set(observed))
            return observed | {daemon} if len(censuses) == 1 else set(observed)

        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        process.returncode = None
        process.poll.return_value = None
        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=census
        ), mock.patch.object(run_xcode_tests, "report_direct_event"), mock.patch.object(
            run_xcode_tests.os, "killpg"
        ), mock.patch.object(
            run_xcode_tests, "signal_direct_identity"
        ) as kill_identity, mock.patch.object(
            run_xcode_tests.time, "sleep", side_effect=AssertionError("kept polling")
        ):
            run_xcode_tests.monitor_direct_command(
                process,
                wrapper,
                run_xcode_tests.DirectReporter(91, b"key"),
                target,
                None,
                -1,
                run_xcode_tests.DirectParentLink(os.getppid(), wrapper_end.fileno()),
            )
        self.assertEqual(censuses, [{wrapper, target}, {wrapper, target, daemon}])
        killed = {call.args[:2] for call in kill_identity.call_args_list}
        self.assertEqual(killed, {(target, signal.SIGKILL), (daemon, signal.SIGKILL)})

    def test_released_stop_kills_known_processes_when_recount_fails(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(900, 9, 80)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        process.returncode = None
        with mock.patch.object(
            run_xcode_tests,
            "observe_direct_descendants",
            side_effect=run_xcode_tests.SimulatorLifecycleError("census failed"),
        ), mock.patch.object(run_xcode_tests.os, "killpg") as killpg, mock.patch.object(
            run_xcode_tests, "signal_direct_identity"
        ) as kill_identity, self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError, "census failed"
        ):
            run_xcode_tests.stop_released_direct_target(process, wrapper, {wrapper, target})
        killpg.assert_called_once_with(900, signal.SIGKILL)
        self.assertEqual(
            [call.args[:2] for call in kill_identity.call_args_list],
            [(target, signal.SIGKILL)],
        )

    def test_released_stop_kills_descendants_when_group_kill_is_refused(self) -> None:
        # Darwin refuses killpg with EPERM while the unreaped target zombie is
        # the group's only member; ESRCH means the group is gone. Neither may
        # skip the identity kills of descendants that left the group.
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(900, 9, 80)
        descendant = darwin_direct_identity(901, 10, 81)
        for refusal in (
            PermissionError(errno.EPERM, "Operation not permitted"),
            ProcessLookupError(errno.ESRCH, "No such process"),
        ):
            with self.subTest(refusal=type(refusal).__name__):
                process = mock.Mock(spec=subprocess.Popen)
                process.pid = target.pid
                process.returncode = None
                with mock.patch.object(
                    run_xcode_tests,
                    "observe_direct_descendants",
                    side_effect=lambda observed: observed | {descendant},
                ), mock.patch.object(
                    run_xcode_tests.os, "killpg", side_effect=refusal
                ) as killpg, mock.patch.object(
                    run_xcode_tests, "signal_direct_identity"
                ) as kill_identity:
                    run_xcode_tests.stop_released_direct_target(
                        process, wrapper, {wrapper, target}
                    )
                killpg.assert_called_once_with(900, signal.SIGKILL)
                killed = {call.args[:2] for call in kill_identity.call_args_list}
                self.assertEqual(
                    killed, {(target, signal.SIGKILL), (descendant, signal.SIGKILL)}
                )

    def test_released_stop_reports_unexpected_group_kill_error(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(900, 9, 80)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        process.returncode = None
        with mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=set
        ), mock.patch.object(
            run_xcode_tests.os, "killpg", side_effect=OSError(errno.EINVAL, "Invalid argument")
        ), mock.patch.object(
            run_xcode_tests, "signal_direct_identity"
        ), self.assertRaises(OSError) as raised:
            run_xcode_tests.stop_released_direct_target(process, wrapper, {wrapper, target})
        self.assertEqual(raised.exception.errno, errno.EINVAL)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin process groups")
    def test_released_stop_survives_group_holding_only_target_zombie(self) -> None:
        # Pins the real errno instead of assuming it: waitid(WNOWAIT) leaves
        # the exited session leader unreaped, as the poll loop does between
        # the target's exit and its reap.
        process = subprocess.Popen([sys.executable, "-c", "pass"], start_new_session=True)
        self.addCleanup(process.wait)
        os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT)
        with self.assertRaises(PermissionError):
            os.killpg(process.pid, 0)
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(process.pid, 9, 80)
        with mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=set
        ), mock.patch.object(
            run_xcode_tests, "signal_direct_identity"
        ) as kill_identity:
            run_xcode_tests.stop_released_direct_target(process, wrapper, {wrapper, target})
        self.assertIsNone(process.returncode)
        self.assertEqual(
            [call.args[:2] for call in kill_identity.call_args_list],
            [(target, signal.SIGKILL)],
        )

    def test_released_stop_failure_stays_secondary_to_monitor_error(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 70)
        target = darwin_direct_identity(900, 9, 80)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        process.returncode = None
        process.poll.return_value = None
        released = run_xcode_tests.DirectParentLink(os.getppid(), -1)
        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests, "observe_direct_descendants", side_effect=lambda observed: observed
        ), mock.patch.object(
            run_xcode_tests, "direct_target_returncode", side_effect=OSError("status read")
        ), mock.patch.object(
            run_xcode_tests, "stop_released_direct_target", side_effect=OSError("kill failed")
        ), self.assertRaisesRegex(OSError, "status read") as raised:
            run_xcode_tests.monitor_direct_command(
                process,
                wrapper,
                run_xcode_tests.DirectReporter(91, b"key"),
                target,
                None,
                -1,
                released,
            )
        self.assertEqual(
            raised.exception.__notes__,
            ["released direct target stop failed: kill failed"],
        )

    def test_tracked_direct_wrapper_reaper_kills_leftover_process(self) -> None:
        process = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        stand_in = mock.Mock(spec=subprocess.Popen)
        run_xcode_tests.track_direct_child(process)
        run_xcode_tests.track_direct_child(stand_in)
        try:
            self.assertEqual(reap_tracked_direct_wrappers(), [process.pid])
            self.assertEqual(process.returncode, -signal.SIGKILL)
            stand_in.poll.assert_not_called()
        finally:
            run_xcode_tests.untrack_direct_child(stand_in)
            process.kill()
            process.wait()
        self.assertFalse(run_xcode_tests.tracked_children_live())

    def test_authenticated_darwin_status_requires_exec_transition(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        pre_exec = darwin_direct_identity(900, 10, 7100837)
        channel = run_xcode_tests.DirectChannel(-1, b"authenticated")
        for event, identity in (("wrapper", wrapper), ("target", pre_exec)):
            apply_authenticated_direct_payload(
                channel,
                {"event": event, "identity": run_xcode_tests.identity_payload(identity)},
            )
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError,
            "status precedes target exec identity",
        ):
            apply_authenticated_direct_payload(
                channel, {"event": "status", "returncode": 0}
            )
        self.assertEqual(channel.sequence, 2)
        self.assertIsNone(channel.returncode)

    def test_authenticated_darwin_wrapper_reports_readiness_only(self) -> None:
        channel = run_xcode_tests.DirectChannel(
            -1, b"authenticated", peer_identity_required=True
        )
        apply_authenticated_direct_payload(channel, {"event": "wrapper"})
        self.assertTrue(channel.wrapper_ready)
        self.assertIsNone(channel.wrapper)
        self.assertEqual(channel.sequence, 1)

    def test_authenticated_darwin_wrapper_rejects_reported_identity(self) -> None:
        identity = darwin_direct_identity(800, 8, 7000000)
        channel = run_xcode_tests.DirectChannel(
            -1, b"authenticated", peer_identity_required=True
        )
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError,
            "invalid direct channel payload",
        ):
            apply_authenticated_direct_payload(
                channel,
                {
                    "event": "wrapper",
                    "identity": run_xcode_tests.identity_payload(identity),
                },
            )
        self.assertFalse(channel.wrapper_ready)
        self.assertEqual(channel.sequence, 0)

    def test_authenticated_darwin_wrapper_rejects_duplicate_readiness(self) -> None:
        channel = run_xcode_tests.DirectChannel(
            -1, b"authenticated", peer_identity_required=True
        )
        apply_authenticated_direct_payload(channel, {"event": "wrapper"})
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError,
            "duplicate direct wrapper identity",
        ):
            apply_authenticated_direct_payload(channel, {"event": "wrapper"})
        self.assertEqual(channel.sequence, 1)

    def test_authenticated_exec_transition_rejects_malformed_versions(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        pre_exec = darwin_direct_identity(900, 10, 7100837)
        malformed_token = list(pre_exec.audit_token or ())
        malformed_token[5] = 901
        cases = {
            "duplicate": pre_exec,
            "reordered": darwin_direct_identity(900, 10, 7100836),
            "malformed": run_xcode_tests.ProcessIdentity(
                900, (10, 0), tuple(malformed_token)
            ),
        }
        for name, candidate in cases.items():
            with self.subTest(name=name):
                channel = run_xcode_tests.DirectChannel(-1, b"authenticated")
                for event, identity in (("wrapper", wrapper), ("target", pre_exec)):
                    apply_authenticated_direct_payload(
                        channel,
                        {"event": event, "identity": run_xcode_tests.identity_payload(identity)},
                    )
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "invalid direct target exec identity",
                ):
                    apply_authenticated_direct_payload(
                        channel,
                        {"event": "target-exec", "identity": run_xcode_tests.identity_payload(candidate)},
                    )
                self.assertEqual(channel.sequence, 2)
                self.assertEqual(channel.target, pre_exec)

    def test_hosted_exec_reports_accept_authenticated_later_peer_generation(
        self,
    ) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        pre_exec = darwin_direct_identity(900, 10, 7100837)
        latest = darwin_direct_identity(900, 10, 7100867)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"authenticated",
            wrapper=wrapper,
            target=pre_exec,
            target_peer=91,
            peer_identity_required=True,
        )
        with mock.patch.object(
            run_xcode_tests,
            "stable_darwin_peer_identity",
            return_value=latest,
        ) as inspect_peer:
            for version in range(7100838, 7100868):
                apply_authenticated_direct_payload(
                    channel,
                    {
                        "event": "target-exec",
                        "identity": run_xcode_tests.identity_payload(
                            darwin_direct_identity(900, 10, version)
                        ),
                    },
                )
        self.assertEqual(channel.target, latest)
        self.assertTrue(channel.target_exec_observed)
        self.assertEqual(inspect_peer.call_count, 30)
        self.assertEqual(len(channel.target_identities), 31)

    def test_authenticated_target_peer_releases_exact_reported_process(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        target = darwin_direct_identity(900, 10, 7100837)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"authenticated",
            wrapper=wrapper,
            target_listener=91,
            target_socket_path=Path("target.sock"),
            peer_identity_required=True,
        )
        with mock.patch.object(
            run_xcode_tests, "direct_audit_pid_version", return_value=7100837
        ), mock.patch.object(
            run_xcode_tests, "bind_direct_peer_identity", return_value=92
        ) as bind, mock.patch.object(
            run_xcode_tests.os, "write", return_value=1
        ) as release:
            run_xcode_tests.apply_direct_target_payload(
                channel,
                {"event": "target", "identity": run_xcode_tests.identity_payload(target)},
                "target",
                time.monotonic() + 1,
            )
        bind.assert_called_once_with(91, Path("target.sock"), target, mock.ANY)
        release.assert_called_once_with(92, b"1")
        self.assertEqual(channel.target_peer, 92)
        self.assertEqual(channel.target, target)

    def test_authenticated_target_peer_rejects_failed_release(self) -> None:
        target = darwin_direct_identity(900, 10, 7100837)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"authenticated",
            wrapper=darwin_direct_identity(800, 8, 7000000),
            target_listener=91,
            target_socket_path=Path("target.sock"),
            peer_identity_required=True,
        )
        with mock.patch.object(
            run_xcode_tests, "direct_audit_pid_version", return_value=7100837
        ), mock.patch.object(
            run_xcode_tests, "bind_direct_peer_identity", return_value=92
        ), mock.patch.object(
            run_xcode_tests.os, "write", return_value=0
        ), self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError,
            "direct target acknowledgement unavailable",
        ):
            run_xcode_tests.apply_direct_target_payload(
                channel,
                {"event": "target", "identity": run_xcode_tests.identity_payload(target)},
                "target",
                time.monotonic() + 1,
            )

    def test_hosted_exec_report_waits_for_parent_peer_generation(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        before_exec = darwin_direct_identity(900, 10, 7100837)
        reported = darwin_direct_identity(900, 10, 7100838)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"authenticated",
            wrapper=wrapper,
            target=before_exec,
            target_peer=91,
            peer_identity_required=True,
        )
        with mock.patch.object(
            run_xcode_tests,
            "stable_darwin_peer_identity",
            side_effect=[before_exec, None, reported],
        ) as inspect_peer:
            apply_authenticated_direct_payload(
                channel,
                {
                    "event": "target-exec",
                    "identity": run_xcode_tests.identity_payload(reported),
                },
                time.monotonic() + 1,
            )
        self.assertEqual(channel.target, reported)
        self.assertEqual(inspect_peer.call_count, 3)

    def test_target_exec_peer_rejects_reuse_regression_and_substitution(
        self,
    ) -> None:
        reported = darwin_direct_identity(900, 10, 7100838)
        substituted_token = list(
            darwin_direct_identity(900, 10, 7100839).audit_token or ()
        )
        substituted_token[5] = 901
        rejected = (
            darwin_direct_identity(900, 10, 7100837),
            darwin_direct_identity(900, 11, 7100839),
            run_xcode_tests.ProcessIdentity(900, (10, 0), tuple(substituted_token)),
            run_xcode_tests.ProcessIdentity(900, (10, 0), None),
            None,
        )
        for current in rejected:
            with self.subTest(current=current):
                channel = run_xcode_tests.DirectChannel(
                    -1,
                    b"authenticated",
                    wrapper=darwin_direct_identity(800, 8, 7000000),
                    target=darwin_direct_identity(900, 10, 7100837),
                    target_peer=91,
                    peer_identity_required=True,
                )
                with mock.patch.object(
                    run_xcode_tests,
                    "stable_darwin_peer_identity",
                    return_value=current,
                ) as inspect_peer, self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "forged direct target exec identity",
                ):
                    apply_authenticated_direct_payload(
                        channel,
                        {
                            "event": "target-exec",
                            "identity": run_xcode_tests.identity_payload(reported),
                        },
                        time.monotonic() + 0.1,
                    )
                self.assertGreaterEqual(inspect_peer.call_count, 1)
                self.assertEqual(channel.sequence, 0)
                self.assertEqual(
                    channel.target,
                    darwin_direct_identity(900, 10, 7100837),
                )

    def test_target_exec_peer_accepts_same_process_credential_change(self) -> None:
        before_exec = darwin_direct_identity(900, 10, 7100837)
        reported = darwin_direct_identity(900, 10, 7100838)
        current_token = list(darwin_direct_identity(900, 10, 7100839).audit_token or ())
        current_token[1] = 501
        current = run_xcode_tests.ProcessIdentity(900, (10, 0), tuple(current_token))
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"authenticated",
            wrapper=darwin_direct_identity(800, 8, 7000000),
            target=before_exec,
            target_peer=91,
            peer_identity_required=True,
        )
        with mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=current
        ):
            apply_authenticated_direct_payload(
                channel,
                {
                    "event": "target-exec",
                    "identity": run_xcode_tests.identity_payload(reported),
                },
            )
        self.assertEqual(channel.target, reported)

    def test_target_exec_peer_accepts_authenticated_report_after_peer_exit(self) -> None:
        parent, target = socket.socketpair()
        try:
            before_exec = darwin_direct_identity(900, 10, 7100837)
            reported = darwin_direct_identity(900, 10, 7100838)
            channel = run_xcode_tests.DirectChannel(
                -1,
                b"authenticated",
                wrapper=darwin_direct_identity(800, 8, 7000000),
                target=before_exec,
                target_peer=parent.fileno(),
                peer_identity_required=True,
            )
            target.close()
            with mock.patch.object(
                run_xcode_tests, "stable_darwin_peer_identity", return_value=None
            ):
                apply_authenticated_direct_payload(
                    channel,
                    {
                        "event": "target-exec",
                        "identity": run_xcode_tests.identity_payload(reported),
                    },
                )
            self.assertEqual(channel.target, reported)
        finally:
            parent.close()
            target.close()

    def test_direct_target_exec_event_rejects_identity_change(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        pre_exec = darwin_direct_identity(900, 10, 7100837)
        replacement = darwin_direct_identity(900, 11, 7100840)
        channel = run_xcode_tests.DirectChannel(
            -1, b"key", wrapper=wrapper, target=pre_exec
        )
        payload = {
            "event": "target-exec",
            "identity": run_xcode_tests.identity_payload(replacement),
        }
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError,
            "invalid direct target exec identity",
        ):
            run_xcode_tests.apply_direct_payload(channel, payload)
        self.assertIs(channel.target, pre_exec)

    def test_direct_channel_closes_descriptor_on_eof_and_invalid_frames(self) -> None:
        cases = [("eof", b"", None), ("malformed", b"{bad}\n", "invalid"), ("truncated", b"{bad", "truncated")]
        for name, content, expected in cases:
            with self.subTest(name=name):
                read_descriptor, write_descriptor = os.pipe()
                os.set_blocking(read_descriptor, False)
                channel = run_xcode_tests.DirectChannel(read_descriptor, b"key")
                os.write(write_descriptor, content)
                os.close(write_descriptor)
                if expected is None:
                    run_xcode_tests.pump_direct_channel(channel, time.monotonic() + 1)
                else:
                    with self.assertRaisesRegex(
                        run_xcode_tests.SimulatorLifecycleError, expected
                    ):
                        run_xcode_tests.pump_direct_channel(
                            channel, time.monotonic() + 1
                        )
                self.assertTrue(channel.closed)
                self.assertEqual(channel.descriptor, -1)
                with self.assertRaises(OSError):
                    os.fstat(read_descriptor)

    def test_malformed_channel_error_survives_descriptor_close_failure(self) -> None:
        channel = run_xcode_tests.DirectChannel(91, b"key", buffer=b"frame\n")
        primary = run_xcode_tests.SimulatorLifecycleError("invalid direct channel message")
        close_error = OSError("descriptor busy")
        with mock.patch.object(
            run_xcode_tests, "apply_direct_message", side_effect=primary
        ), mock.patch.object(
            run_xcode_tests.os, "close", side_effect=close_error
        ) as close:
            with self.assertRaises(
                run_xcode_tests.SimulatorLifecycleError
            ) as raised:
                run_xcode_tests.pump_direct_channel(channel, time.monotonic() + 1)
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary), "invalid direct channel message")
        self.assertIn(
            "direct channel cleanup error: descriptor close failed: descriptor busy",
            exception_evidence(primary),
        )
        self.assertTrue(channel.closed)
        self.assertEqual(channel.descriptor, -1)
        close.assert_called_once_with(91)

    def assert_transferred_target_peer_cleanup(
        self, primary: BaseException
    ) -> None:
        key = b"authenticated"
        wrapper = darwin_direct_identity(3333, 30, 40)
        target = darwin_direct_identity(4444, 31, 41)
        channel = run_xcode_tests.DirectChannel(
            80,
            key,
            buffer=direct_frame(key, 1, {
                "event": "target",
                "identity": run_xcode_tests.identity_payload(target),
            }),
            wrapper=wrapper,
            peer_identity_required=True,
            target_listener=91,
            target_socket_path=Path("target.sock"),
        )
        with mock.patch.object(
            run_xcode_tests, "direct_audit_pid_version", return_value=40
        ), mock.patch.object(
            run_xcode_tests, "bind_direct_peer_identity", return_value=92
        ), mock.patch.object(
            run_xcode_tests.os, "write", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaises(type(primary)) as raised:
                run_xcode_tests.pump_direct_channel(channel, time.monotonic() + 1)
        self.assertIs(raised.exception, primary)
        self.assertTrue(channel.closed)
        self.assertEqual(close.call_args_list, [mock.call(80), mock.call(92)])
        run_xcode_tests.close_direct_channel(channel)
        self.assertEqual(close.call_args_list, [mock.call(80), mock.call(92)])

    def test_transferred_target_peer_closes_on_keyboard_interrupt(self) -> None:
        self.assert_transferred_target_peer_cleanup(KeyboardInterrupt("target"))

    def test_transferred_target_peer_closes_on_system_exit(self) -> None:
        self.assert_transferred_target_peer_cleanup(SystemExit("target"))

    def test_target_transfer_survives_interrupt_before_final_publication(self) -> None:
        wrapper = darwin_direct_identity(3333, 30, 40)
        target = darwin_direct_identity(4444, 31, 41)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper=wrapper,
            target_listener=91,
            target_socket_path=Path("target.sock"),
            peer_identity_required=True,
        )
        payload = {
            "event": "target",
            "identity": run_xcode_tests.identity_payload(target),
        }
        closed: list[int] = []
        def bind(*_args: object) -> int:
            run_xcode_tests.os.close(91)
            return 92

        with mock.patch.object(
            run_xcode_tests, "direct_audit_pid_version", return_value=40
        ), mock.patch.object(
            run_xcode_tests, "bind_direct_peer_identity", side_effect=bind
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=closed.append):
            interrupt_before_attribute_store(
                run_xcode_tests.apply_direct_target_payload,
                "target_peer",
                lambda: run_xcode_tests.apply_direct_target_payload(
                    channel, payload, "target", None
                ),
            )
            run_xcode_tests.close_direct_channel(channel)
        self.assertEqual(sorted(closed), [91, 92])

    def test_wrapper_transfer_survives_interrupt_before_final_publication(self) -> None:
        identity = darwin_direct_identity(3333, 30, 40)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper_listener=81,
            wrapper_socket_path=Path("wrapper.sock"),
            peer_identity_required=True,
            wrapper_ready=True,
        )
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = identity.pid
        closed: list[int] = []
        def bind(*_args: object) -> tuple[int, run_xcode_tests.ProcessIdentity]:
            run_xcode_tests.os.close(81)
            return 82, identity

        with mock.patch.object(
            run_xcode_tests, "pump_direct_channel"
        ), mock.patch.object(
            run_xcode_tests,
            "bind_direct_wrapper_peer",
            side_effect=bind,
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=closed.append):
            interrupt_before_attribute_store(
                run_xcode_tests.await_direct_identity,
                "wrapper_peer",
                lambda: run_xcode_tests.await_direct_identity(channel, process, None),
            )
            run_xcode_tests.close_direct_channel(channel)
        self.assertEqual(sorted(closed), [81, 82])

    def test_target_listener_close_interrupt_is_not_retried(self) -> None:
        primary = KeyboardInterrupt("target listener close interrupted")
        wrapper = darwin_direct_identity(3333, 30, 40)
        target = darwin_direct_identity(4444, 31, 41)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper=wrapper,
            target_listener=91,
            target_socket_path=Path("target.sock"),
            peer_identity_required=True,
        )
        payload = {
            "event": "target",
            "identity": run_xcode_tests.identity_payload(target),
        }
        closed: list[int] = []

        def close(descriptor: int) -> None:
            closed.append(descriptor)
            if descriptor == 91:
                raise primary

        with mock.patch.object(
            run_xcode_tests, "direct_audit_pid_version", return_value=40
        ), mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "await_peer_identity_matching_wrapper", return_value=target
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.apply_direct_target_payload(
                    channel, payload, "target", None
                )
            self.assertIs(raised.exception, primary)
            run_xcode_tests.close_direct_channel(channel)
        self.assertEqual(closed.count(91), 1)
        self.assertEqual(closed.count(92), 1)

    def test_wrapper_listener_close_interrupt_is_not_retried(self) -> None:
        primary = KeyboardInterrupt("wrapper listener close interrupted")
        identity = darwin_direct_identity(3333, 30, 40)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper_listener=81,
            wrapper_socket_path=Path("wrapper.sock"),
            peer_identity_required=True,
            wrapper_ready=True,
        )
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = identity.pid
        closed: list[int] = []

        def close(descriptor: int) -> None:
            closed.append(descriptor)
            if descriptor == 81:
                raise primary

        with mock.patch.object(
            run_xcode_tests, "pump_direct_channel"
        ), mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=82
        ), mock.patch.object(
            run_xcode_tests, "await_direct_wrapper_peer_identity", return_value=identity
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.await_direct_identity(channel, process, None)
            self.assertIs(raised.exception, primary)
            run_xcode_tests.close_direct_channel(channel)
        self.assertEqual(closed.count(81), 1)
        self.assertEqual(closed.count(82), 1)

    def direct_adoption_fixture(
        self, descriptors: set[int] | None = None
    ) -> tuple[
        run_xcode_tests.DirectSpawnResources,
        run_xcode_tests.DirectPeerEndpoints,
    ]:
        resources = run_xcode_tests.DirectSpawnResources(
            descriptors={61, 62, 63} if descriptors is None else descriptors
        )
        endpoints = run_xcode_tests.DirectPeerEndpoints(
            Path("wrapper.sock"),
            Path("target.sock"),
            Path("wrapper-target.sock"),
            62,
            63,
        )
        return resources, endpoints

    def test_adoption_restores_partially_removed_source_owners(self) -> None:
        descriptors = InterruptingDescriptorSet({61, 62, 63})
        resources, endpoints = self.direct_adoption_fixture(descriptors)
        with mock.patch.object(run_xcode_tests.os, "set_blocking"):
            with self.assertRaises(KeyboardInterrupt):
                run_xcode_tests.adopt_direct_channel(
                    resources, 61, b"key", endpoints
                )
        closed: list[int] = []
        with mock.patch.object(run_xcode_tests.os, "close", side_effect=closed.append):
            run_xcode_tests.cleanup_direct_spawn(resources, None)
        self.assertEqual(sorted(closed), [61, 62, 63])

    def test_adoption_survives_every_successful_path_opcode_interrupt(self) -> None:
        resources, endpoints = self.direct_adoption_fixture()
        baseline_closed: list[int] = []
        with mock.patch.object(
            run_xcode_tests.os, "set_blocking"
        ), mock.patch.object(
            run_xcode_tests.os, "close", side_effect=baseline_closed.append
        ):
            offsets, channel = traced_opcode_offsets(
                run_xcode_tests.adopt_direct_channel,
                lambda: run_xcode_tests.adopt_direct_channel(
                    resources, 61, b"key", endpoints
                ),
            )
            run_xcode_tests.close_direct_channel(channel)
        self.assertEqual(sorted(baseline_closed), [61, 62, 63])
        for offset in offsets:
            with self.subTest(offset=offset):
                resources, endpoints = self.direct_adoption_fixture()
                closed: list[int] = []
                with mock.patch.object(
                    run_xcode_tests.os, "set_blocking"
                ), mock.patch.object(
                    run_xcode_tests.os, "close", side_effect=closed.append
                ):
                    interrupt_at_opcode(
                        run_xcode_tests.adopt_direct_channel,
                        offset,
                        lambda: run_xcode_tests.adopt_direct_channel(
                            resources, 61, b"key", endpoints
                        ),
                        f"adoption interrupted at {offset}",
                    )
                    run_xcode_tests.cleanup_direct_spawn(resources, None)
                    gc.collect()
                self.assertEqual(sorted(closed), [61, 62, 63])

    def test_worker_pipe_return_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(
            run_xcode_tests.acquire_pipe_descriptors, "pipe2"
        )

        def operation_factory() -> tuple[Callable[[], object], Callable[[], None]]:
            resources = run_xcode_tests.DirectSpawnResources()
            return (
                lambda: run_xcode_tests.register_direct_pipe(resources),
                lambda: run_xcode_tests.cleanup_direct_spawn(resources, None),
            )

        assert_repeated_worker_boundary_closes(
            self, run_xcode_tests.acquire_pipe_descriptors, offset, operation_factory
        )

    def test_worker_listener_duplicate_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(
            run_xcode_tests.acquire_duplicate_descriptor, "fcntl"
        )

        def operation_factory() -> tuple[Callable[[], object], Callable[[], None]]:
            directory = tempfile.TemporaryDirectory()
            resources = run_xcode_tests.DirectSpawnResources()
            path = Path(directory.name) / "listener.sock"

            def cleanup() -> None:
                run_xcode_tests.cleanup_direct_spawn(resources, None)
                directory.cleanup()

            return lambda: run_xcode_tests.acquire_direct_listener(resources, path), cleanup

        assert_repeated_worker_boundary_closes(
            self, run_xcode_tests.acquire_duplicate_descriptor, offset, operation_factory
        )

    def test_worker_peer_duplicate_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(
            run_xcode_tests.acquire_duplicate_descriptor, "fcntl"
        )

        def operation_factory() -> tuple[Callable[[], object], Callable[[], None]]:
            directory = tempfile.TemporaryDirectory()
            path = Path(directory.name) / "peer.sock"
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(path))
            listener.listen(1)

            def cleanup() -> None:
                listener.close()
                directory.cleanup()

            return lambda: run_xcode_tests.connect_direct_peer(path), cleanup

        assert_repeated_worker_boundary_closes(
            self, run_xcode_tests.acquire_duplicate_descriptor, offset, operation_factory
        )

    def test_worker_atomic_root_open_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(run_xcode_tests.acquire_open_descriptor, "open")
        assert_repeated_worker_boundary_closes(
            self,
            run_xcode_tests.acquire_open_descriptor,
            offset,
            lambda: (lambda: run_xcode_tests.open_atomic_directory(Path("/")), lambda: None),
        )

    def test_worker_atomic_component_open_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(
            run_xcode_tests.acquire_open_descriptor, "openat"
        )

        def operation_factory() -> tuple[Callable[[], object], Callable[[], None]]:
            directory = tempfile.TemporaryDirectory()
            path = run_xcode_tests.canonical_atomic_path(Path(directory.name))
            return lambda: run_xcode_tests.open_atomic_directory(path), directory.cleanup

        assert_repeated_worker_boundary_closes(
            self, run_xcode_tests.acquire_open_descriptor, offset, operation_factory
        )

    def test_worker_atomic_temporary_open_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(
            run_xcode_tests.acquire_open_descriptor, "openat"
        )
        occurrence = len(Path("/private/tmp/ap13").parts)

        def operation_factory() -> tuple[Callable[[], object], Callable[[], None]]:
            directory = tempfile.TemporaryDirectory(dir="/private/tmp")
            target = Path(directory.name) / "ack.json"
            temporary = run_xcode_tests.atomic_temporary_path(target)
            operation = lambda: run_xcode_tests.open_atomic_write(target, temporary)
            return operation, directory.cleanup

        assert_repeated_worker_boundary_closes(
            self,
            run_xcode_tests.acquire_open_descriptor,
            offset,
            operation_factory,
            occurrence,
        )

    def test_worker_atomic_duplicate_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(
            run_xcode_tests.acquire_duplicate_descriptor, "fcntl"
        )

        def operation_factory() -> tuple[Callable[[], object], Callable[[], None]]:
            read_descriptor, write_descriptor = os.pipe()

            def cleanup() -> None:
                os.close(read_descriptor)
                os.close(write_descriptor)

            operation = lambda: run_xcode_tests.open_atomic_stream(read_descriptor)
            return operation, cleanup

        assert_repeated_worker_boundary_closes(
            self, run_xcode_tests.acquire_duplicate_descriptor, offset, operation_factory
        )

    def test_worker_socket_duplicate_is_owned_before_publication(self) -> None:
        offset = opcode_after_named_call(
            run_xcode_tests.acquire_duplicate_descriptor, "fcntl"
        )

        def operation_factory() -> tuple[Callable[[], object], Callable[[], None]]:
            local, remote = socket.socketpair()

            def cleanup() -> None:
                local.close()
                remote.close()

            return lambda: run_xcode_tests.duplicate_direct_socket(local.fileno()), cleanup

        assert_repeated_worker_boundary_closes(
            self, run_xcode_tests.acquire_duplicate_descriptor, offset, operation_factory
        )

    def test_duplicate_descriptor_publication_interrupt_closes_real_fd(self) -> None:
        local, remote = socket.socketpair()
        duplicates: list[int] = []
        real_dup = run_xcode_tests.acquire_duplicate_descriptor
        offsets = [
            instruction.offset
            for instruction in dis.get_instructions(
                run_xcode_tests.duplicate_direct_socket
            )
            if instruction.opname == "STORE_FAST" and instruction.argval == "duplicate"
        ]

        duplicate = recorded_descriptor_acquisition(real_dup, duplicates)

        try:
            self.assertEqual(len(offsets), 1)
            with mock.patch.object(
                run_xcode_tests, "acquire_duplicate_descriptor", side_effect=duplicate
            ):
                interrupt_at_opcode(
                    run_xcode_tests.duplicate_direct_socket,
                    offsets[0],
                    lambda: run_xcode_tests.duplicate_direct_socket(local.fileno()),
                    "duplicate publication interrupted",
                )
            gc.collect()
            os.fstat(local.fileno())
            with self.assertRaises(OSError):
                os.fstat(duplicates[0])
        finally:
            local.close()
            remote.close()

    def test_direct_pipe_owner_publication_interrupt_closes_real_fds(self) -> None:
        resources = run_xcode_tests.DirectSpawnResources()
        captured: list[int] = []
        real_pipe = run_xcode_tests.acquire_pipe_descriptors
        open_pipe = recorded_pipe_acquisition(real_pipe, captured)

        primary = DirectSpawnCleanupSignal("direct pipe owner publication interrupted")
        offset = unique_opcode_offset(
            run_xcode_tests.register_direct_pipe, "STORE_FAST", "owners"
        )
        with mock.patch.object(
            run_xcode_tests, "acquire_pipe_descriptors", side_effect=open_pipe
        ):
            interrupt_with_base_exception_at_opcode(
                run_xcode_tests.register_direct_pipe,
                offset,
                lambda: run_xcode_tests.register_direct_pipe(resources),
                primary,
            )
        primary.__traceback__ = None
        gc.collect()
        self.assertEqual(resources.descriptors, set())
        for descriptor in captured:
            with self.assertRaises(OSError):
                os.fstat(descriptor)

    def test_direct_pipe_return_interrupt_preserves_registered_real_fds(self) -> None:
        resources = run_xcode_tests.DirectSpawnResources()
        descriptors: list[int] = []
        real_pipe = run_xcode_tests.acquire_pipe_descriptors
        open_pipe = recorded_pipe_acquisition(real_pipe, descriptors)

        primary = DirectSpawnCleanupSignal("direct pipe return interrupted")
        offset = unique_opcode_offset(run_xcode_tests.acquire_direct_pipe, "RETURN_VALUE")
        try:
            with mock.patch.object(
                run_xcode_tests, "acquire_pipe_descriptors", side_effect=open_pipe
            ):
                interrupt_with_base_exception_at_opcode(
                    run_xcode_tests.acquire_direct_pipe,
                    offset,
                    lambda: run_xcode_tests.acquire_direct_pipe(resources),
                    primary,
                )
            self.assertEqual(resources.descriptors, set(descriptors))
            for descriptor in descriptors:
                os.fstat(descriptor)
            self.assertEqual(run_xcode_tests.cleanup_direct_spawn(resources, None), [])
            for descriptor in descriptors:
                with self.assertRaises(OSError):
                    os.fstat(descriptor)
        finally:
            run_xcode_tests.cleanup_direct_spawn(resources, None)

    def test_direct_pipe_partial_publication_preserves_registry_owner(self) -> None:
        primary = DirectSpawnCleanupSignal("descriptor add interrupted")
        published = PublishingThenInterruptingDescriptorSet(primary)
        resources = run_xcode_tests.DirectSpawnResources(descriptors=published)
        descriptors: list[int] = []
        real_pipe = run_xcode_tests.acquire_pipe_descriptors
        open_pipe = recorded_pipe_acquisition(real_pipe, descriptors)

        try:
            with mock.patch.object(
                run_xcode_tests, "acquire_pipe_descriptors", side_effect=open_pipe
            ):
                with self.assertRaises(DirectSpawnCleanupSignal) as raised:
                    run_xcode_tests.register_direct_pipe(resources)
            self.assertIs(raised.exception, primary)
            self.assertEqual(resources.descriptors, {descriptors[0]})
            os.fstat(descriptors[0])
            with self.assertRaises(OSError):
                os.fstat(descriptors[1])
            self.assertEqual(run_xcode_tests.cleanup_direct_spawn(resources, None), [])
        finally:
            run_xcode_tests.cleanup_direct_spawn(resources, None)

    def test_listener_owner_publication_interrupt_closes_real_fd(self) -> None:
        resources = run_xcode_tests.DirectSpawnResources()
        captured: list[int] = []
        real_duplicate = run_xcode_tests.acquire_duplicate_descriptor
        duplicate = recorded_descriptor_acquisition(real_duplicate, captured)

        offsets = [
            instruction.offset
            for instruction in dis.get_instructions(
                run_xcode_tests.register_direct_listener
            )
            if instruction.opname == "STORE_FAST" and instruction.argval == "owner"
        ]
        primary = DirectSpawnCleanupSignal("listener owner publication interrupted")
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
            run_xcode_tests, "acquire_duplicate_descriptor", side_effect=duplicate
        ):
            path = Path(directory) / "listener.sock"
            interrupt_with_base_exception_at_opcode(
                run_xcode_tests.register_direct_listener,
                offsets[-1],
                lambda: run_xcode_tests.register_direct_listener(resources, path),
                primary,
            )
        primary.__traceback__ = None
        gc.collect()
        self.assertEqual(resources.descriptors, set())
        with self.assertRaises(OSError):
            os.fstat(captured[0])

    def test_direct_listener_return_interrupt_preserves_registered_real_fd(self) -> None:
        resources = run_xcode_tests.DirectSpawnResources()
        captured: list[int] = []
        real_duplicate = run_xcode_tests.acquire_duplicate_descriptor
        primary = DirectSpawnCleanupSignal("direct listener return interrupted")
        duplicate = recorded_descriptor_acquisition(real_duplicate, captured)

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "listener.sock"
            offset = unique_opcode_offset(
                run_xcode_tests.acquire_direct_listener, "RETURN_VALUE"
            )
            with mock.patch.object(
                run_xcode_tests, "acquire_duplicate_descriptor", side_effect=duplicate
            ):
                interrupt_with_base_exception_at_opcode(
                    run_xcode_tests.acquire_direct_listener,
                    offset,
                    lambda: run_xcode_tests.acquire_direct_listener(resources, path),
                    primary,
                )
            self.assertEqual(resources.descriptors, set(captured))
            os.fstat(captured[0])
            self.assertEqual(run_xcode_tests.cleanup_direct_spawn(resources, None), [])
            with self.assertRaises(OSError):
                os.fstat(captured[0])

    def test_direct_peer_inner_return_interrupt_closes_real_fd(self) -> None:
        captured: list[int] = []
        original_init = run_xcode_tests.DirectDescriptorOwner.__init__

        def record_owner(
            owner: run_xcode_tests.DirectDescriptorOwner,
            descriptor: int | run_xcode_tests.AcquiredDescriptor,
        ) -> None:
            captured.append(
                descriptor.fileno()
                if isinstance(descriptor, run_xcode_tests.AcquiredDescriptor)
                else descriptor
            )
            original_init(owner, descriptor)

        primary = DirectSpawnCleanupSignal("direct peer inner return interrupted")
        offset = unique_opcode_offset(
            run_xcode_tests.open_direct_peer_owner, "RETURN_VALUE"
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "peer.sock"
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(path))
            listener.listen(1)
            try:
                with mock.patch.object(
                    run_xcode_tests.DirectDescriptorOwner, "__init__", record_owner
                ):
                    interrupt_with_base_exception_at_opcode(
                        run_xcode_tests.open_direct_peer_owner,
                        offset,
                        lambda: run_xcode_tests.open_direct_peer_owner(path),
                        primary,
                    )
                primary.__traceback__ = None
                gc.collect()
                with self.assertRaises(OSError):
                    os.fstat(captured[0])
            finally:
                listener.close()

    def test_direct_peer_return_interrupt_closes_unpublished_real_fd(self) -> None:
        captured: list[int] = []
        real_open = run_xcode_tests.open_direct_peer_owner
        primary = DirectSpawnCleanupSignal("direct peer return interrupted")

        def open_peer(path: Path) -> run_xcode_tests.DirectDescriptorOwner:
            owner = real_open(path)
            captured.append(owner.fileno())
            return owner

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "peer.sock"
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(path))
            listener.listen(1)
            try:
                offset = unique_opcode_offset(
                    run_xcode_tests.connect_direct_peer, "RETURN_VALUE"
                )
                with mock.patch.object(
                    run_xcode_tests, "open_direct_peer_owner", side_effect=open_peer
                ):
                    interrupt_with_base_exception_at_opcode(
                        run_xcode_tests.connect_direct_peer,
                        offset,
                        lambda: run_xcode_tests.connect_direct_peer(path),
                        primary,
                    )
                primary.__traceback__ = None
                gc.collect()
                with self.assertRaises(OSError):
                    os.fstat(captured[0])
            finally:
                listener.close()

    def assert_descriptor_closed(self, descriptor: int) -> None:
        with self.assertRaises(OSError):
            os.fstat(descriptor)

    def assert_direct_post_close_interruption(
        self, offset: int, primary: BaseException, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = run_xcode_tests.DirectDescriptorOwner(descriptor)
        try:
            if finalizer:
                swallow_worker_base_exception_at_opcode(
                    run_xcode_tests.DirectDescriptorOwner._close_pending,
                    offset,
                    lambda: run_xcode_tests.interruption_safe_call(owner.__del__),
                    primary,
                )
            else:
                interrupt_worker_with_base_exception_at_opcode(
                    run_xcode_tests.DirectDescriptorOwner._close_pending,
                    offset,
                    owner.close,
                    primary,
                )
            self.assert_descriptor_closed(descriptor)
        finally:
            owner.close()
            os.close(peer)

    def assert_acquired_post_close_interruption(
        self, offset: int, primary: BaseException, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        acquired = run_xcode_tests.AcquiredDescriptor(descriptor)
        try:
            if finalizer:
                swallow_current_base_exception_at_opcode(
                    run_xcode_tests.AcquiredDescriptor.close,
                    offset,
                    acquired.__del__,
                    primary,
                )
            else:
                interrupt_worker_with_base_exception_at_opcode(
                    run_xcode_tests.AcquiredDescriptor.close,
                    offset,
                    lambda: run_xcode_tests.interruption_safe_call(acquired.close),
                    primary,
                )
            self.assert_descriptor_closed(descriptor)
        finally:
            acquired.close()
            os.close(peer)

    def test_descriptor_cleanup_survives_post_close_control_exceptions(self) -> None:
        direct_offset = opcode_after_store(
            run_xcode_tests.DirectDescriptorOwner._close_pending, "_armed"
        )
        acquired_offset = opcode_after_named_call(
            run_xcode_tests.AcquiredDescriptor.close, "release"
        )
        exception_types = (KeyboardInterrupt, SystemExit, DirectSpawnCleanupSignal)
        for iteration in range(3):
            for exception_type in exception_types:
                for finalizer in (False, True):
                    with self.subTest(
                        iteration=iteration,
                        exception_type=exception_type.__name__,
                        finalizer=finalizer,
                        owner="direct",
                    ):
                        self.assert_direct_post_close_interruption(
                            direct_offset, exception_type("post-close"), finalizer
                        )
                    with self.subTest(
                        iteration=iteration,
                        exception_type=exception_type.__name__,
                        finalizer=finalizer,
                        owner="acquired",
                    ):
                        self.assert_acquired_post_close_interruption(
                            acquired_offset, exception_type("post-close"), finalizer
                        )

    def test_descriptor_cleanup_retries_preclose_control_exceptions(self) -> None:
        direct_offset = unique_opcode_offset(
            run_xcode_tests.DirectDescriptorOwner._close_pending,
            "LOAD_GLOBAL",
            "DESCRIPTOR_CLOSE_LOCK",
        )
        acquired_offset = unique_opcode_offset(
            run_xcode_tests.AcquiredDescriptor._close_owned,
            "LOAD_GLOBAL",
            "DESCRIPTOR_CLOSE_LOCK",
        )
        for exception_type in (
            KeyboardInterrupt,
            SystemExit,
            DirectSpawnCleanupSignal,
        ):
            with self.subTest(exception_type=exception_type.__name__, owner="direct"):
                descriptor, peer = os.pipe()
                owner = run_xcode_tests.DirectDescriptorOwner(descriptor)
                try:
                    interrupt_worker_with_base_exception_at_opcode(
                        run_xcode_tests.DirectDescriptorOwner._close_pending,
                        direct_offset,
                        owner.close,
                        exception_type("pre-close"),
                    )
                    self.assert_descriptor_closed(descriptor)
                finally:
                    owner.close()
                    os.close(peer)
            with self.subTest(exception_type=exception_type.__name__, owner="acquired"):
                descriptor, peer = os.pipe()
                acquired = run_xcode_tests.AcquiredDescriptor(descriptor)
                try:
                    interrupt_worker_with_base_exception_at_opcode(
                        run_xcode_tests.AcquiredDescriptor._close_owned,
                        acquired_offset,
                        acquired.close,
                        exception_type("pre-close"),
                    )
                    self.assert_descriptor_closed(descriptor)
                finally:
                    acquired.close()
                    os.close(peer)

    def test_descriptor_owner_close_interrupt_finishes_real_fd(self) -> None:
        descriptor, peer = os.pipe()
        owner = run_xcode_tests.DirectDescriptorOwner(descriptor)
        offset = unique_opcode_offset(
            run_xcode_tests.DirectDescriptorOwner._close_owned,
            "LOAD_ATTR",
            "_close_pending",
        )
        try:
            interrupt_worker_with_base_exception_at_opcode(
                run_xcode_tests.DirectDescriptorOwner._close_owned,
                offset,
                owner.close,
                KeyboardInterrupt("descriptor close interrupted after disarm"),
            )
            self.assertEqual(owner.fileno(), -1)
            self.assert_descriptor_closed(descriptor)
        finally:
            owner.close()
            os.close(peer)

    def test_descriptor_owner_does_not_close_reused_fd_after_uncertain_close(
        self,
    ) -> None:
        descriptor, peer = os.pipe()
        owner = run_xcode_tests.DirectDescriptorOwner(descriptor)
        primary = KeyboardInterrupt("real close interrupted")
        real_close = os.close
        calls: list[int] = []

        def close(candidate: int) -> None:
            calls.append(candidate)
            real_close(candidate)
            replacement = os.open(os.devnull, os.O_RDONLY)
            if replacement != candidate:
                os.dup2(replacement, candidate)
                real_close(replacement)
            raise primary

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
                with self.assertRaises(KeyboardInterrupt) as raised:
                    owner.close()
                owner.close()
            self.assertIs(raised.exception, primary)
            self.assertEqual(calls, [descriptor])
            os.fstat(descriptor)
        finally:
            real_close(descriptor)
            real_close(peer)

    def test_acquired_descriptor_does_not_close_reused_fd_after_uncertain_close(
        self,
    ) -> None:
        descriptor, peer = os.pipe()
        acquired = run_xcode_tests.AcquiredDescriptor(descriptor)
        primary = SystemExit("real close interrupted")
        real_close = os.close
        calls: list[int] = []

        def close(candidate: int) -> None:
            calls.append(candidate)
            real_close(candidate)
            replacement = os.open(os.devnull, os.O_RDONLY)
            if replacement != candidate:
                os.dup2(replacement, candidate)
                real_close(replacement)
            raise primary

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
                with self.assertRaises(SystemExit) as raised:
                    acquired.close()
                acquired.close()
            self.assertIs(raised.exception, primary)
            self.assertEqual(calls, [descriptor])
            os.fstat(descriptor)
        finally:
            real_close(descriptor)
            real_close(peer)

    def assert_control_close_error_is_not_retried(
        self, exception_type: type[BaseException], direct: bool
    ) -> None:
        descriptor = 82
        primary = exception_type("close interrupted")
        calls: list[int] = []
        owner = (
            run_xcode_tests.DirectDescriptorOwner(descriptor)
            if direct
            else run_xcode_tests.AcquiredDescriptor(descriptor)
        )

        def close(candidate: int) -> None:
            calls.append(candidate)
            raise primary

        with mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
            with self.assertRaises(exception_type) as raised:
                owner.close()
            owner.close()
        self.assertIs(raised.exception, primary)
        self.assertEqual(calls, [descriptor])

    def test_descriptor_close_control_error_is_not_retried(self) -> None:
        for exception_type in (
            KeyboardInterrupt,
            SystemExit,
            DirectSpawnCleanupSignal,
        ):
            for direct in (False, True):
                with self.subTest(
                    exception_type=exception_type.__name__, direct=direct
                ):
                    self.assert_control_close_error_is_not_retried(
                        exception_type, direct
                    )

    def assert_control_close_error_retries_open_descriptor(
        self, exception_type: type[BaseException], direct: bool
    ) -> None:
        descriptor, peer = os.pipe()
        primary = exception_type("close interrupted while descriptor remained open")
        calls: list[int] = []
        owner = (
            run_xcode_tests.DirectDescriptorOwner(descriptor)
            if direct
            else run_xcode_tests.AcquiredDescriptor(descriptor)
        )
        real_close = os.close

        def close(candidate: int) -> None:
            calls.append(candidate)
            if len(calls) == 1:
                raise primary
            real_close(candidate)

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
                with self.assertRaises(exception_type) as raised:
                    owner.close()
            self.assertIs(raised.exception, primary)
            self.assertEqual(calls, [descriptor, descriptor])
            self.assert_descriptor_closed(descriptor)
        finally:
            owner.close()
            real_close(peer)

    def test_descriptor_close_control_error_retries_open_descriptor(self) -> None:
        for exception_type in (
            KeyboardInterrupt,
            SystemExit,
            DirectSpawnCleanupSignal,
        ):
            for direct in (False, True):
                with self.subTest(
                    exception_type=exception_type.__name__, direct=direct
                ):
                    self.assert_control_close_error_retries_open_descriptor(
                        exception_type, direct
                    )

    def descriptor_owner(
        self, direct: bool, descriptor: int
    ) -> run_xcode_tests.DirectDescriptorOwner | run_xcode_tests.AcquiredDescriptor:
        if direct:
            return run_xcode_tests.DirectDescriptorOwner(descriptor)
        return run_xcode_tests.AcquiredDescriptor(descriptor)

    def assert_owner_recoverable(
        self,
        owner: run_xcode_tests.DirectDescriptorOwner
        | run_xcode_tests.AcquiredDescriptor,
        descriptor: int,
        direct: bool,
    ) -> None:
        if direct:
            self.assertTrue(owner._armed)
            self.assertEqual(owner._pending_descriptor, descriptor)
            state = owner._pending_close_state
        else:
            self.assertEqual(owner.value, descriptor)
            state = owner._descriptor_close_state
        self.assertIsNotNone(state)
        self.assertTrue(state.uncertain)
        self.assertFalse(state.closed)

    def assert_owner_disarmed(
        self,
        owner: run_xcode_tests.DirectDescriptorOwner
        | run_xcode_tests.AcquiredDescriptor,
        direct: bool,
    ) -> None:
        if direct:
            self.assertFalse(owner._armed)
            self.assertEqual(owner._pending_descriptor, -1)
            self.assertIsNone(owner._pending_close_state)
        else:
            self.assertEqual(owner.value, -1)
            self.assertIsNone(owner._descriptor_close_state)

    def test_finalizers_do_not_wait_for_workers_while_close_lock_is_owned(
        self,
    ) -> None:
        for direct in (False, True):
            for armed in (False, True):
                with self.subTest(direct=direct, armed=armed):
                    result = subprocess.run(
                        [
                            sys.executable,
                            "-c",
                            FINALIZER_LOCK_CASE_SOURCE,
                            "direct" if direct else "acquired",
                            "armed" if armed else "unarmed",
                        ],
                        cwd=ROOT,
                        capture_output=True,
                        text=True,
                        timeout=3,
                        check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)

    def assert_unknown_close_state_retains_owner(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = self.descriptor_owner(direct, descriptor)
        primary = HostileCleanupSignal("close state unknown")
        state_error = HostileFormattingError("identity check unavailable")
        calls: list[int] = []

        def close(candidate: int) -> None:
            calls.append(candidate)
            raise primary

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close), \
                mock.patch.object(
                    run_xcode_tests,
                    "descriptor_close_completed",
                    side_effect=state_error,
                ):
                if finalizer:
                    owner.__del__()
                else:
                    with self.assertRaises(HostileCleanupSignal) as raised:
                        owner.close()
                    self.assertIs(raised.exception, primary)
            self.assertEqual(calls, [descriptor, descriptor])
            os.fstat(descriptor)
            self.assert_owner_recoverable(owner, descriptor, direct)
            evidence = exception_evidence(primary)
            self.assertTrue(evidence.startswith("close state unknown; "))
            self.assertIn("descriptor close state check failed", evidence)
            self.assertIn("descriptor close recovery failed", evidence)
            self.assert_hostile_formatters_unused(primary)
            self.assert_hostile_os_formatters_unused(state_error)
            owner.close()
            owner.close()
            owner.__del__()
            self.assert_owner_disarmed(owner, direct)
            self.assert_descriptor_closed(descriptor)
        finally:
            owner.close()
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)

    def test_unknown_close_state_preserves_one_recoverable_owner(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_unknown_close_state_retains_owner(direct, finalizer)

    def assert_reused_descriptor_survives_unknown_state(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = self.descriptor_owner(direct, descriptor)
        primary = DirectSpawnCleanupSignal("close completed before interruption")
        state_error = HostileFormattingError("post-close identity unavailable")
        calls: list[int] = []

        def close(candidate: int) -> None:
            calls.append(candidate)
            SYSTEM_OS_CLOSE(candidate)
            reuse_descriptor_number(candidate)
            raise primary

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close), \
                mock.patch.object(
                    run_xcode_tests,
                    "descriptor_close_completed",
                    side_effect=state_error,
                ):
                if finalizer:
                    owner.__del__()
                else:
                    with self.assertRaises(DirectSpawnCleanupSignal) as raised:
                        owner.close()
                    self.assertIs(raised.exception, primary)
            self.assertEqual(calls, [descriptor])
            self.assert_owner_disarmed(owner, direct)
            owner.close()
            owner.__del__()
            os.fstat(descriptor)
        finally:
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)

    def test_reused_descriptor_survives_unknown_post_close_state(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_reused_descriptor_survives_unknown_state(
                        direct, finalizer
                    )

    def assert_reused_descriptor_survives_disarm_error(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = self.descriptor_owner(direct, descriptor)
        primary = HostileCleanupSignal("ownership disarm interrupted")
        owner_type = type(owner)
        original_disarm = owner_type._disarm_closed
        close_calls: list[int] = []
        disarm_calls: list[int] = []

        def close(candidate: int) -> None:
            close_calls.append(candidate)
            SYSTEM_OS_CLOSE(candidate)

        def disarm(candidate_owner: object, candidate: int) -> None:
            disarm_calls.append(candidate)
            if len(disarm_calls) == 1:
                reuse_descriptor_number(candidate)
                raise primary
            original_disarm(candidate_owner, candidate)

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close), \
                mock.patch.object(owner_type, "_disarm_closed", new=disarm):
                if finalizer:
                    owner.__del__()
                else:
                    with self.assertRaises(HostileCleanupSignal) as raised:
                        owner.close()
                    self.assertIs(raised.exception, primary)
            self.assertEqual(close_calls, [descriptor])
            self.assertEqual(disarm_calls, [descriptor, descriptor])
            self.assert_owner_disarmed(owner, direct)
            owner.close()
            owner.__del__()
            os.fstat(descriptor)
        finally:
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)

    def test_disarm_error_after_reuse_never_closes_replacement(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_reused_descriptor_survives_disarm_error(
                        direct, finalizer
                    )

    def assert_transient_unknown_state_finishes_cleanup(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = self.descriptor_owner(direct, descriptor)
        primary = DirectSpawnCleanupSignal("pre-close interruption")
        state_error = HostileFormattingError("first identity check unavailable")
        calls: list[int] = []

        def close(candidate: int) -> None:
            calls.append(candidate)
            if len(calls) == 1:
                raise primary
            SYSTEM_OS_CLOSE(candidate)

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close), \
                mock.patch.object(
                    run_xcode_tests,
                    "descriptor_close_completed",
                    side_effect=state_error,
                ):
                if finalizer:
                    owner.__del__()
                else:
                    with self.assertRaises(DirectSpawnCleanupSignal) as raised:
                        owner.close()
                    self.assertIs(raised.exception, primary)
            self.assertEqual(calls, [descriptor, descriptor])
            self.assert_owner_disarmed(owner, direct)
            self.assert_descriptor_closed(descriptor)
            owner.close()
            owner.__del__()
        finally:
            owner.close()
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)

    def test_transient_unknown_state_closes_original_exactly_once(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_transient_unknown_state_finishes_cleanup(
                        direct, finalizer
                    )

    def test_lock_held_close_completes_without_worker_wait(self) -> None:
        for direct in (False, True):
            for armed in (False, True):
                with self.subTest(direct=direct, armed=armed):
                    result = subprocess.run(
                        [
                            sys.executable,
                            "-c",
                            ROUND49_LOCK_CLOSE_CASE_SOURCE,
                            "direct" if direct else "acquired",
                            "armed" if armed else "unarmed",
                        ],
                        cwd=ROOT,
                        capture_output=True,
                        text=True,
                        timeout=10,
                        check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)

    def assert_spoofed_capture_retains_open_owner(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = self.descriptor_owner(direct, descriptor)
        primary = KeyboardInterrupt("close failed while descriptor stayed open")
        real_fstat = os.fstat

        def close(candidate: int) -> None:
            raise primary

        def fstat(candidate: int) -> object:
            if candidate == descriptor:
                raise OSError(errno.EBADF, "spoofed bad descriptor")
            return real_fstat(candidate)

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close), \
                mock.patch.object(run_xcode_tests.os, "fstat", side_effect=fstat):
                try:
                    if finalizer:
                        owner.__del__()
                    else:
                        owner.close()
                except BaseException:
                    pass
            real_fstat(descriptor)
            self.assert_owner_recoverable(owner, descriptor, direct)
            owner.close()
            owner.close()
            owner.__del__()
            self.assert_owner_disarmed(owner, direct)
            self.assert_descriptor_closed(descriptor)
        finally:
            owner.close()
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)

    def test_spoofed_capture_retains_open_owner(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_spoofed_capture_retains_open_owner(direct, finalizer)

    def assert_late_check_failure_retains_open_owner(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = self.descriptor_owner(direct, descriptor)
        primary = SystemExit("close failed while descriptor stayed open")
        real_fstat = os.fstat
        checks = []

        def close(candidate: int) -> None:
            raise primary

        def fstat(candidate: int) -> object:
            checks.append(candidate)
            if candidate == descriptor and len(checks) > 1:
                raise OSError(errno.EBADF, "late identity check unavailable")
            return real_fstat(candidate)

        try:
            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close), \
                mock.patch.object(run_xcode_tests.os, "fstat", side_effect=fstat):
                try:
                    if finalizer:
                        owner.__del__()
                    else:
                        owner.close()
                except BaseException:
                    pass
            real_fstat(descriptor)
            self.assert_owner_recoverable(owner, descriptor, direct)
            owner.close()
            owner.__del__()
            self.assert_owner_disarmed(owner, direct)
            self.assert_descriptor_closed(descriptor)
        finally:
            owner.close()
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)

    def test_late_check_failure_retains_open_owner(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_late_check_failure_retains_open_owner(direct, finalizer)

    def assert_alias_close_after_reuse_spares_replacement(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        canonical = self.descriptor_owner(direct, descriptor)
        alias = self.descriptor_owner(direct, descriptor)
        try:
            canonical.close()
            reuse_descriptor_number(descriptor)
            if finalizer:
                alias.__del__()
            else:
                alias.close()
            os.fstat(descriptor)
            self.assert_owner_disarmed(alias, direct)
            alias.close()
            alias.__del__()
            os.fstat(descriptor)
        finally:
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)
            canonical.close()
            alias.close()

    def test_alias_close_after_reuse_spares_replacement(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_alias_close_after_reuse_spares_replacement(
                        direct, finalizer
                    )

    def assert_owner_close_after_external_reuse_spares_replacement(
        self, direct: bool, finalizer: bool
    ) -> None:
        descriptor, peer = os.pipe()
        owner = self.descriptor_owner(direct, descriptor)
        try:
            SYSTEM_OS_CLOSE(descriptor)
            reuse_descriptor_number(descriptor)
            if finalizer:
                owner.__del__()
            else:
                owner.close()
            os.fstat(descriptor)
            self.assert_owner_disarmed(owner, direct)
        finally:
            close_test_descriptor(descriptor)
            close_test_descriptor(peer)
            owner.close()

    def test_owner_close_after_external_reuse_spares_replacement(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                with self.subTest(direct=direct, finalizer=finalizer):
                    self.assert_owner_close_after_external_reuse_spares_replacement(
                        direct, finalizer
                    )

    def assert_same_identity_reuse_after_disarm_error(
        self, direct: bool, finalizer: bool, always: bool
    ) -> None:
        handle, path = tempfile.mkstemp(prefix="round49-reuse-")
        os.close(handle)
        descriptor = os.open(path, os.O_RDONLY)
        owner = None
        try:
            owner = self.descriptor_owner(direct, descriptor)
            owner_type = type(owner)
            original_disarm = owner_type._disarm_closed
            primary = KeyboardInterrupt("ownership disarm interrupted")
            real_close = SYSTEM_OS_CLOSE
            close_calls: list[int] = []
            disarm_calls: list[int] = []

            def close(candidate: int) -> None:
                close_calls.append(candidate)
                real_close(candidate)

            def disarm(candidate_owner: object, candidate: int) -> None:
                disarm_calls.append(candidate)
                if len(disarm_calls) == 1 or always:
                    same = os.open(path, os.O_RDONLY)
                    if same != candidate:
                        os.dup2(same, candidate)
                        real_close(same)
                    raise primary
                original_disarm(candidate_owner, candidate)

            with mock.patch.object(run_xcode_tests.os, "close", side_effect=close), \
                mock.patch.object(owner_type, "_disarm_closed", new=disarm):
                try:
                    if finalizer:
                        owner.__del__()
                    else:
                        owner.close()
                except BaseException:
                    pass
            self.assertEqual(close_calls, [descriptor])
            os.fstat(descriptor)
        finally:
            if owner is not None:
                owner.close()
            close_test_descriptor(descriptor)
            os.unlink(path)

    def test_same_identity_reuse_after_disarm_error(self) -> None:
        for direct in (False, True):
            for finalizer in (False, True):
                for always in (False, True):
                    with self.subTest(
                        direct=direct, finalizer=finalizer, always=always
                    ):
                        self.assert_same_identity_reuse_after_disarm_error(
                            direct, finalizer, always
                        )

    def test_duplicate_descriptor_owner_is_disarmed_before_fd_reuse(self) -> None:
        descriptor, peer = os.pipe()
        canonical = run_xcode_tests.DirectDescriptorOwner(descriptor)
        alias = run_xcode_tests.DirectDescriptorOwner(descriptor)
        replacement = -1
        try:
            run_xcode_tests.close_direct_channel_owners((canonical, alias))
            with self.assertRaises(OSError):
                os.fstat(descriptor)
            replacement = os.open(os.devnull, os.O_RDONLY)
            if replacement != descriptor:
                os.dup2(replacement, descriptor)
                os.close(replacement)
                replacement = descriptor
            alias.close()
            os.fstat(replacement)
        finally:
            if replacement >= 0:
                os.close(replacement)
            os.close(peer)

    def test_duplicate_socket_alias_is_disarmed_before_fd_reuse(self) -> None:
        canonical, peer = socket.socketpair()
        descriptor = canonical.fileno()
        alias = SYSTEM_SOCKET_TYPE(fileno=descriptor)
        replacement = -1
        try:
            run_xcode_tests.close_direct_channel_owners((canonical, alias))
            with self.assertRaises(OSError):
                os.fstat(descriptor)
            replacement = os.open(os.devnull, os.O_RDONLY)
            if replacement != descriptor:
                os.dup2(replacement, descriptor)
                os.close(replacement)
                replacement = descriptor
            alias.close()
            os.fstat(replacement)
        finally:
            canonical.close()
            alias.close()
            peer.close()
            if replacement >= 0:
                os.close(replacement)

    def test_adoption_preserves_primary_across_partial_real_fd_restore(self) -> None:
        pipes = [os.pipe() for _ in range(3)]
        descriptors = [pair[0] for pair in pipes]
        primary = KeyboardInterrupt("descriptor transfer interrupted")
        restore_errors = (
            SystemExit("mutating restore interrupted"),
            HostileCleanupSignal("rejecting restore interrupted"),
        )
        source = PartiallyRestoringDescriptorSet(
            set(descriptors), primary, restore_errors
        )
        resources, endpoints = self.direct_adoption_fixture(source)
        endpoints = replace(
            endpoints,
            wrapper_listener=descriptors[1],
            target_listener=descriptors[2],
        )
        try:
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.adopt_direct_channel(
                    resources, descriptors[0], b"key", endpoints
                )
            self.assertIs(raised.exception, primary)
            raised.exception.__traceback__ = None
            gc.collect()
            self.assertEqual(source, {descriptors[0], descriptors[2]})
            os.fstat(descriptors[0])
            with self.assertRaises(OSError):
                os.fstat(descriptors[1])
            os.fstat(descriptors[2])
            evidence = exception_evidence(primary)
            self.assertIn("mutating restore interrupted", evidence)
            self.assertIn("rejecting restore interrupted", evidence)
        finally:
            run_xcode_tests.cleanup_direct_spawn(resources, None)
            for _descriptor, peer in pipes:
                os.close(peer)

    def assert_channel_close_attempts_every_descriptor(
        self, cleanup_error: BaseException
    ) -> None:
        channel = run_xcode_tests.DirectChannel(
            80,
            b"key",
            wrapper_listener=81,
            wrapper_peer=82,
            target_listener=83,
            target_peer=84,
        )
        secondary = HostileCleanupSignal("second close failed")
        calls: list[int] = []

        def close(descriptor: int) -> None:
            calls.append(descriptor)
            if descriptor == 80:
                raise cleanup_error
            if descriptor == 82:
                raise secondary

        with mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
            with self.assertRaises(type(cleanup_error)) as raised:
                run_xcode_tests.close_direct_channel(channel)
            run_xcode_tests.close_direct_channel(channel)
        self.assertIs(raised.exception, cleanup_error)
        self.assertEqual(calls, [80, 81, 82, 83, 84])
        self.assertIn(
            "additional descriptor close failed: second close failed",
            exception_evidence(cleanup_error),
        )
        self.assertEqual(
            (
                secondary.string_calls,
                secondary.representation_calls,
                secondary.argument_reads,
            ),
            (0, 0, 0),
        )
        self.assertTrue(channel.closed)
        self.assertEqual(
            (
                channel.descriptor,
                channel.wrapper_listener,
                channel.wrapper_peer,
                channel.target_listener,
                channel.target_peer,
            ),
            (-1, -1, -1, -1, -1),
        )

    def test_channel_close_continues_after_keyboard_interrupt(self) -> None:
        self.assert_channel_close_attempts_every_descriptor(
            KeyboardInterrupt("first close interrupted")
        )

    def test_channel_close_continues_after_system_exit(self) -> None:
        self.assert_channel_close_attempts_every_descriptor(
            SystemExit("first close exited")
        )

    def test_channel_close_continues_after_hostile_formatter(self) -> None:
        cleanup = HostileCleanupSignal("first close hostile")
        self.assert_channel_close_attempts_every_descriptor(cleanup)
        self.assertEqual(
            (cleanup.string_calls, cleanup.representation_calls, cleanup.argument_reads),
            (0, 0, 0),
        )

    def assert_channel_primary_preserved(
        self,
        cleanup_error: BaseException,
        primary: BaseException | None = None,
    ) -> None:
        channel = run_xcode_tests.DirectChannel(
            80, b"key", buffer=b"frame\n", wrapper_peer=82
        )
        primary = primary or run_xcode_tests.SimulatorLifecycleError(
            "invalid direct message"
        )
        calls: list[int] = []

        def close(descriptor: int) -> None:
            calls.append(descriptor)
            if descriptor == 80:
                raise cleanup_error

        with mock.patch.object(
            run_xcode_tests, "apply_direct_message", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=close):
            with self.assertRaises(type(primary)) as raised:
                run_xcode_tests.pump_direct_channel(channel, time.monotonic() + 1)
            run_xcode_tests.close_direct_channel(channel)
        self.assertIs(raised.exception, primary)
        self.assertEqual(calls, [80, 82])
        cleanup_detail = exception_evidence(cleanup_error)
        self.assertIn(cleanup_detail, exception_evidence(primary))
        self.assertTrue(
            any(
                cleanup_detail in note
                for note in object.__getattribute__(primary, "__notes__")
            )
        )

    def test_channel_primary_wins_cleanup_keyboard_interrupt(self) -> None:
        self.assert_channel_primary_preserved(
            KeyboardInterrupt("cleanup interrupted")
        )

    def test_channel_primary_wins_cleanup_system_exit(self) -> None:
        self.assert_channel_primary_preserved(SystemExit("cleanup exited"))

    def test_channel_primary_and_cleanup_formatters_are_never_called(self) -> None:
        primary = HostileCleanupSignal("primary")
        cleanup = HostileCleanupSignal("cleanup")
        self.assert_channel_primary_preserved(cleanup, primary)
        for error in (primary, cleanup):
            self.assertEqual(
                (error.string_calls, error.representation_calls, error.argument_reads),
                (0, 0, 0),
            )

    def test_direct_channel_deadline_prevents_further_authenticated_work(self) -> None:
        read_descriptor, write_descriptor = os.pipe()
        os.set_blocking(read_descriptor, False)
        channel = run_xcode_tests.DirectChannel(read_descriptor, b"key")
        channel.buffer = direct_frame(
            channel.key,
            1,
            {"event": "wrapper", "identity": run_xcode_tests.identity_payload(
                run_xcode_tests.ProcessIdentity(123, (1, 2))
            )},
        )
        try:
            run_xcode_tests.pump_direct_channel(channel, time.monotonic() - 1)
            self.assertEqual(channel.sequence, 0)
            self.assertNotEqual(channel.buffer, b"")
        finally:
            os.close(write_descriptor)
            run_xcode_tests.close_direct_channel(channel)

    def test_direct_channel_deadline_expiry_stops_buffered_frame_loop(self) -> None:
        read_descriptor, write_descriptor = os.pipe()
        os.set_blocking(read_descriptor, False)
        channel = run_xcode_tests.DirectChannel(
            read_descriptor,
            b"key",
            wrapper=run_xcode_tests.ProcessIdentity(1, (1, 1)),
            target=run_xcode_tests.ProcessIdentity(2, (2, 2)),
        )
        frames = b"".join(
            direct_frame(
                channel.key,
                sequence,
                {"event": "descendant", "identity": run_xcode_tests.identity_payload(
                    run_xcode_tests.ProcessIdentity(sequence + 2, (sequence + 2, 3))
                )},
            )
            for sequence in range(1, run_xcode_tests.DIRECT_CHANNEL_WORK_PER_PUMP + 1)
        )
        channel.buffer = frames
        try:
            with mock.patch.object(
                run_xcode_tests.time, "monotonic", side_effect=[9.0, 10.0]
            ):
                run_xcode_tests.pump_direct_channel(channel, 10.0)
            self.assertEqual(channel.sequence, 0)
            self.assertEqual(channel.buffer, frames)
        finally:
            os.close(write_descriptor)
            run_xcode_tests.close_direct_channel(channel)

    def test_linux_direct_signal_uses_pidfd_before_identity_recheck(self) -> None:
        identity = run_xcode_tests.ProcessIdentity(2222, (10, 20))
        events: list[str] = []
        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests.os, "pidfd_open", create=True,
            side_effect=lambda *_args: events.append("open") or 91,
        ), mock.patch.object(
            run_xcode_tests, "current_direct_identity",
            side_effect=lambda *_args: events.append("inspect") or identity,
        ), mock.patch.object(
            run_xcode_tests.signal, "pidfd_send_signal", create=True,
            side_effect=lambda *_args: events.append("signal"),
        ), mock.patch.object(
            run_xcode_tests.os, "close", side_effect=lambda *_args: events.append("close")
        ):
            self.assertTrue(
                run_xcode_tests.signal_direct_identity(
                    identity, signal.SIGTERM, time.monotonic() + 1
                )
            )
        self.assertEqual(events, ["open", "inspect", "signal", "close"])

    def test_linux_direct_signal_rejects_reused_pid_after_pidfd_open(self) -> None:
        identity = run_xcode_tests.ProcessIdentity(2222, (10, 20))
        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests.os, "pidfd_open", create=True, return_value=91
        ), mock.patch.object(
            run_xcode_tests, "current_direct_identity", return_value=None
        ), mock.patch.object(
            run_xcode_tests.signal, "pidfd_send_signal", create=True
        ) as send, mock.patch.object(run_xcode_tests.os, "close") as close:
            self.assertFalse(
                run_xcode_tests.signal_direct_identity(
                    identity, signal.SIGTERM, time.monotonic() + 1
                )
            )
        send.assert_not_called()
        close.assert_called_once_with(91)

    def test_darwin_direct_signal_uses_retained_token_after_census_deadline(self) -> None:
        identity = darwin_direct_identity(2222, 10, 41)
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "signal_audit_token", return_value=True
        ) as send, mock.patch.object(
            run_xcode_tests, "current_direct_identity"
        ) as inspect:
            self.assertTrue(
                run_xcode_tests.signal_direct_identity(
                    identity, signal.SIGKILL, time.monotonic() - 1
                )
            )
        send.assert_called_once_with(identity.audit_token, signal.SIGKILL)
        inspect.assert_not_called()

    def test_direct_child_snapshot_rejects_reused_unrelated_pid(self) -> None:
        parent = run_xcode_tests.ProcessIdentity(1111, (10, 20))
        replacement = run_xcode_tests.ProcessIdentity(2222, (30, 40))

        def current_identity(pid: int) -> run_xcode_tests.ProcessIdentity:
            return parent if pid == parent.pid else replacement

        with mock.patch.object(
            run_xcode_tests, "direct_process_identity", side_effect=current_identity
        ), mock.patch.object(
            run_xcode_tests, "direct_child_process_ids", return_value=[replacement.pid]
        ), mock.patch.object(
            run_xcode_tests, "direct_child_identity", return_value=None
        ):
            children = run_xcode_tests.observed_direct_children(parent)
        self.assertEqual(children, set())

    def test_direct_child_identity_rejects_pid_reuse_during_binding(self) -> None:
        parent = run_xcode_tests.ProcessIdentity(1111, (10, 20))
        departed = run_xcode_tests.ProcessIdentity(2222, (30, 40))
        replacement = run_xcode_tests.ProcessIdentity(2222, (50, 60))
        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests,
            "direct_process_record",
            side_effect=[
                (departed, parent.pid),
                (replacement, parent.pid),
            ],
        ):
            identity = run_xcode_tests.direct_child_identity(parent, departed.pid)
        self.assertIsNone(identity)

    def test_darwin_child_identity_rejects_public_identity_churn(self) -> None:
        parent = darwin_direct_identity(1111, 10, 20)
        departed = darwin_direct_identity(2222, 30, 40)
        replacement = darwin_direct_identity(2222, 50, 60)
        with mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            side_effect=[parent, departed, replacement, parent],
        ), mock.patch.object(
            run_xcode_tests,
            "direct_child_process_ids",
            side_effect=[[departed.pid], [departed.pid]],
        ):
            identity = run_xcode_tests.darwin_direct_child_identity(
                parent, departed.pid
            )
        self.assertIsNone(identity)

    def test_darwin_child_identity_accepts_stable_public_identity(self) -> None:
        parent = darwin_direct_identity(1111, 10, 20)
        child = darwin_direct_identity(2222, 30, 40)
        with mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            side_effect=[parent, child, child, parent],
        ), mock.patch.object(
            run_xcode_tests,
            "direct_child_process_ids",
            side_effect=[[child.pid], [child.pid]],
        ):
            identity = run_xcode_tests.darwin_direct_child_identity(parent, child.pid)
        self.assertEqual(identity, child)

    def test_darwin_child_identity_rejects_parent_exec_churn(self) -> None:
        parent = darwin_direct_identity(1111, 10, 20)
        exec_parent = darwin_direct_identity(1111, 10, 21)
        child = darwin_direct_identity(2222, 30, 40)
        with mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            side_effect=[parent, child, child, exec_parent],
        ), mock.patch.object(
            run_xcode_tests,
            "direct_child_process_ids",
            side_effect=[[child.pid], [child.pid]],
        ):
            identity = run_xcode_tests.darwin_direct_child_identity(parent, child.pid)
        self.assertIsNone(identity)

    def test_direct_wrapper_identity_retries_transient_lookup_failures(self) -> None:
        identity = run_xcode_tests.ProcessIdentity(2222, (30, 40))
        with mock.patch.object(
            run_xcode_tests,
            "direct_wrapper_process_identity",
            side_effect=[None, None, identity],
        ) as inspect, mock.patch.object(run_xcode_tests.time, "sleep") as sleep:
            result = run_xcode_tests.await_direct_process_identity(
                identity.pid, time.monotonic() + 1
            )
        self.assertEqual(result, identity)
        self.assertEqual(inspect.call_count, 3)
        self.assertEqual(sleep.call_count, 2)

    def test_direct_wrapper_identity_lookup_has_hard_deadline(self) -> None:
        entered = threading.Event()
        release = threading.Event()
        finished = threading.Event()

        def stalled_identity(_pid: int) -> None:
            entered.set()
            release.wait(1)
            finished.set()
            raise RuntimeError("released stalled identity lookup")

        try:
            with mock.patch.object(
                run_xcode_tests,
                "direct_wrapper_process_identity",
                side_effect=stalled_identity,
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "direct wrapper identity deadline expired",
                ):
                    run_xcode_tests.await_direct_process_identity(
                        2222, time.monotonic() + 0.02
                    )
            self.assertTrue(entered.is_set())
        finally:
            release.set()
            self.assertTrue(finished.wait(1))

    def test_direct_wrapper_identity_exhaustion_fails_closed(self) -> None:
        def immediate(operation: Callable[[], object], *_args: object) -> object:
            return operation()

        with mock.patch.object(
            run_xcode_tests, "direct_wrapper_process_identity", return_value=None
        ), mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=[0.0, 0.0, 1.0]
        ), mock.patch.object(
            run_xcode_tests.time, "sleep"
        ), mock.patch.object(
            run_xcode_tests, "deadline_call", side_effect=immediate
        ):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "direct wrapper process identity unavailable",
            ):
                run_xcode_tests.await_direct_process_identity(2222, 1.0)

    def test_direct_child_authenticates_identity_setup_failure(self) -> None:
        failure = run_xcode_tests.OperationDeadlineExpired(
            "direct wrapper identity deadline expired"
        )
        with mock.patch.object(
            run_xcode_tests, "read_direct_key", return_value=b"k" * 32
        ), mock.patch.object(
            run_xcode_tests, "LIBPROC", None
        ), mock.patch.object(
            run_xcode_tests, "connect_direct_peer", return_value=94
        ), mock.patch.object(run_xcode_tests.os, "close"), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ) as configure, mock.patch.object(
            run_xcode_tests, "await_direct_process_identity", side_effect=failure
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ) as report, mock.patch.object(
            run_xcode_tests, "await_direct_release", side_effect=RuntimeError("stop child")
        ) as release, mock.patch.object(
            run_xcode_tests, "spawn_gated_direct_target"
        ) as spawn:
            with self.assertRaisesRegex(RuntimeError, "stop child"):
                run_xcode_tests.direct_child(
                    91,
                    92,
                    93,
                    "wrapper",
                    "parent-target",
                    "wrapper-target",
                    4321,
                    ["target"],
                )
        release.assert_called_once_with(run_xcode_tests.DirectParentLink(4321, 94))
        configure.assert_called_once_with()
        reporter, payload = report.call_args.args
        self.assertEqual((reporter.descriptor, reporter.key), (91, b"k" * 32))
        self.assertEqual(
            payload,
            {"event": "error", "message": "direct wrapper identity deadline expired"},
        )
        spawn.assert_not_called()

    def test_darwin_wrapper_authentication_uses_parent_peer_identity(self) -> None:
        identity = darwin_direct_identity(os.getpid(), 30, 40)
        reporter = run_xcode_tests.DirectReporter(91, b"key")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ) as report, mock.patch.object(
            run_xcode_tests,
            "read_direct_wrapper_acknowledgement",
            return_value=identity,
        ) as read, mock.patch.object(
            run_xcode_tests, "direct_audit_pid_version", return_value=40
        ), mock.patch.object(
            run_xcode_tests, "await_direct_process_identity"
        ) as census, mock.patch.object(run_xcode_tests.os, "close") as close:
            observed = run_xcode_tests.authenticate_direct_wrapper(reporter, 92)
        self.assertEqual(observed, identity)
        report.assert_called_once_with(reporter, {"event": "wrapper"})
        read.assert_called_once_with(92, mock.ANY)
        census.assert_not_called()
        close.assert_called_once_with(92)

    def test_darwin_wrapper_authentication_rejects_parent_substitution(self) -> None:
        identity = darwin_direct_identity(os.getpid() + 1, 30, 40)
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ), mock.patch.object(
            run_xcode_tests,
            "read_direct_wrapper_acknowledgement",
            return_value=identity,
        ), mock.patch.object(run_xcode_tests.os, "close"):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "invalid direct wrapper acknowledgement",
            ):
                run_xcode_tests.authenticate_direct_wrapper(
                    run_xcode_tests.DirectReporter(91, b"key"), 92
                )

    def test_wrapper_ack_close_failure_preserves_lifecycle_error(self) -> None:
        identity = darwin_direct_identity(os.getpid() + 1, 30, 40)
        close_error = OSError("ack close failure")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ), mock.patch.object(
            run_xcode_tests,
            "read_direct_wrapper_acknowledgement",
            return_value=identity,
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=close_error):
            with self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
                run_xcode_tests.authenticate_direct_wrapper(
                    run_xcode_tests.DirectReporter(91, b"key"), 92
                )
        self.assertEqual(str(raised.exception), "invalid direct wrapper acknowledgement")
        self.assertIn(
            "acknowledgement close failed: ack close failure",
            exception_evidence(raised.exception),
        )

    def test_wrapper_ack_close_failure_preserves_deadline_error(self) -> None:
        primary = run_xcode_tests.OperationDeadlineExpired("ack deadline expired")
        close_error = OSError("ack close failure")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ), mock.patch.object(
            run_xcode_tests,
            "read_direct_wrapper_acknowledgement",
            side_effect=primary,
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=close_error):
            with self.assertRaises(run_xcode_tests.OperationDeadlineExpired) as raised:
                run_xcode_tests.authenticate_direct_wrapper(
                    run_xcode_tests.DirectReporter(91, b"key"), 92
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary), "ack deadline expired")
        self.assertIn(
            "acknowledgement close failed: ack close failure",
            exception_evidence(primary),
        )

    def test_wrapper_ack_close_failure_surfaces_without_primary_error(self) -> None:
        identity = darwin_direct_identity(os.getpid(), 30, 40)
        close_error = OSError("ack close failure")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ), mock.patch.object(
            run_xcode_tests,
            "read_direct_wrapper_acknowledgement",
            return_value=identity,
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=close_error):
            with self.assertRaises(OSError) as raised:
                run_xcode_tests.authenticate_direct_wrapper(
                    run_xcode_tests.DirectReporter(91, b"key"), 92
                )
        self.assertIs(raised.exception, close_error)

    def test_wrapper_ack_setup_interrupt_closes_descriptor_once(self) -> None:
        primary = SystemExit("subreaper interrupted")
        with mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaises(SystemExit) as raised:
                run_xcode_tests.authenticate_direct_wrapper(
                    run_xcode_tests.DirectReporter(91, b"key"), 92
                )
        self.assertIs(raised.exception, primary)
        close.assert_called_once_with(92)

    def test_wrapper_ack_interrupt_preserves_primary_when_close_interrupts(self) -> None:
        primary = KeyboardInterrupt("ack read interrupted")
        cleanup = SystemExit("ack close interrupted")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ), mock.patch.object(
            run_xcode_tests,
            "read_direct_wrapper_acknowledgement",
            side_effect=primary,
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=cleanup) as close:
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.authenticate_direct_wrapper(
                    run_xcode_tests.DirectReporter(91, b"key"), 92
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary).splitlines()[0], "ack read interrupted")
        self.assertIn(
            "acknowledgement close failed: ack close interrupted",
            exception_evidence(primary),
        )
        close.assert_called_once_with(92)

    def test_wrapper_ack_close_interrupt_surfaces_without_primary(self) -> None:
        identity = darwin_direct_identity(os.getpid(), 30, 40)
        cleanup = SystemExit("ack close interrupted")
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "configure_direct_subreaper"
        ), mock.patch.object(
            run_xcode_tests, "report_direct_event"
        ), mock.patch.object(
            run_xcode_tests,
            "read_direct_wrapper_acknowledgement",
            return_value=identity,
        ), mock.patch.object(
            run_xcode_tests, "direct_audit_pid_version", return_value=40
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=cleanup) as close:
            with self.assertRaises(SystemExit) as raised:
                run_xcode_tests.authenticate_direct_wrapper(
                    run_xcode_tests.DirectReporter(91, b"key"), 92
                )
        self.assertIs(raised.exception, cleanup)
        close.assert_called_once_with(92)

    def test_direct_wrapper_acknowledgement_round_trip(self) -> None:
        identity = darwin_direct_identity(os.getpid(), 30, 40)
        read_descriptor, write_descriptor = os.pipe()
        try:
            run_xcode_tests.write_direct_wrapper_acknowledgement(
                write_descriptor, identity
            )
            observed = run_xcode_tests.read_direct_wrapper_acknowledgement(
                read_descriptor, time.monotonic() + 1
            )
        finally:
            os.close(read_descriptor)
            os.close(write_descriptor)
        self.assertEqual(observed, identity)

    def test_direct_wrapper_acknowledgement_rejects_unbound_content(self) -> None:
        identity = darwin_direct_identity(os.getpid(), 30, 40)
        payload = run_xcode_tests.identity_payload(identity)
        cases = {
            "extra field": run_xcode_tests.json.dumps(
                {**payload, "source": "child"}
            ).encode()
            + b"\n",
            "trailing frame": run_xcode_tests.direct_wrapper_acknowledgement(identity)
            + b"{}\n",
        }
        for name, content in cases.items():
            with self.subTest(name=name):
                read_descriptor, write_descriptor = os.pipe()
                try:
                    os.write(write_descriptor, content)
                    os.close(write_descriptor)
                    write_descriptor = -1
                    with self.assertRaisesRegex(
                        run_xcode_tests.SimulatorLifecycleError,
                        "invalid direct wrapper acknowledgement",
                    ):
                        run_xcode_tests.read_direct_wrapper_acknowledgement(
                            read_descriptor, time.monotonic() + 1
                        )
                finally:
                    os.close(read_descriptor)
                    if write_descriptor >= 0:
                        os.close(write_descriptor)

    def test_stable_darwin_process_info_rejects_uniqueid_churn(self) -> None:
        first = run_xcode_tests.ProcUniqueIdentifierInfo()
        first.p_uniqueid = 10
        first.p_idversion = 20
        second = run_xcode_tests.ProcUniqueIdentifierInfo()
        second.p_uniqueid = 11
        second.p_idversion = 20
        library = mock.Mock()

        def read_bsd_info(
            pid: int, _flavor: int, _arg: int, pointer: object, _size: int
        ) -> int:
            pointer._obj.pbi_pid = pid  # type: ignore[attr-defined]
            return ctypes.sizeof(run_xcode_tests.ProcBSDInfo)

        library.proc_pidinfo.side_effect = read_bsd_info
        with mock.patch.object(run_xcode_tests, "LIBPROC", library), mock.patch.object(
            run_xcode_tests,
            "unique_identifier_info",
            side_effect=[first, second],
        ):
            record = run_xcode_tests.stable_darwin_process_info(2222)
        self.assertIsNone(record)

    def test_darwin_direct_identity_uses_only_public_process_apis(self) -> None:
        token = darwin_direct_identity(2222, 10, 20).audit_token
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "darwin_process_audit_token",
            side_effect=[token, token],
        ), mock.patch.object(
            run_xcode_tests,
            "darwin_process_start_abstime",
            side_effect=[10, 10],
        ), mock.patch.object(
            run_xcode_tests, "unique_identifier_info"
        ) as unique, mock.patch.object(
            run_xcode_tests, "direct_process_record"
        ) as record:
            identity = run_xcode_tests.direct_process_identity(2222)
        self.assertEqual(identity, darwin_direct_identity(2222, 10, 20))
        record.assert_not_called()
        unique.assert_not_called()

    def test_darwin_start_identity_uses_public_rusage_v0(self) -> None:
        library = mock.Mock()

        def read_rusage(pid: int, flavor: int, pointer: object) -> int:
            self.assertEqual((pid, flavor), (2222, run_xcode_tests.RUSAGE_INFO_V0))
            pointer._obj.ri_proc_start_abstime = 123  # type: ignore[attr-defined]
            return 0

        library.proc_pid_rusage.side_effect = read_rusage
        with mock.patch.object(run_xcode_tests, "LIBPROC", library):
            observed = run_xcode_tests.darwin_process_start_abstime(2222)
        self.assertEqual(observed, 123)

    def test_darwin_start_identity_rejects_failed_or_zero_rusage(self) -> None:
        library = mock.Mock()
        with mock.patch.object(run_xcode_tests, "LIBPROC", library):
            library.proc_pid_rusage.return_value = 1
            self.assertIsNone(run_xcode_tests.darwin_process_start_abstime(2222))
            library.proc_pid_rusage.return_value = 0
            self.assertIsNone(run_xcode_tests.darwin_process_start_abstime(2222))

    def test_darwin_task_audit_token_uses_public_task_info(self) -> None:
        library = mock.Mock()

        def read_token(
            task: int, flavor: int, values: object, count: object
        ) -> int:
            self.assertEqual((task, flavor), (99, run_xcode_tests.TASK_AUDIT_TOKEN))
            observed_count = count._obj.value  # type: ignore[attr-defined]
            self.assertEqual(observed_count, run_xcode_tests.TASK_AUDIT_TOKEN_COUNT)
            token = ctypes.cast(
                values, ctypes.POINTER(run_xcode_tests.AuditToken)
            ).contents
            token.values[5], token.values[7] = 2222, 20
            return 0

        library.task_info.side_effect = read_token
        with mock.patch.object(run_xcode_tests, "LIBSYSTEM", library):
            observed = run_xcode_tests.darwin_task_audit_token(99, 2222)
        self.assertEqual(observed, darwin_direct_identity(2222, 10, 20).audit_token)

    def test_darwin_self_identity_survives_peer_token_unavailability(self) -> None:
        expected = darwin_direct_identity(os.getpid(), 8, 20).audit_token
        library = mock.Mock()
        library.mach_task_self.return_value = 99
        with mock.patch.object(
            run_xcode_tests, "LIBSYSTEM", library
        ), mock.patch.object(
            run_xcode_tests,
            "darwin_task_audit_token",
            return_value=expected,
        ) as task_token, mock.patch.object(
            run_xcode_tests.socket,
            "socketpair",
            side_effect=OSError("direct wrapper identity unavailable"),
        ) as socketpair:
            observed = run_xcode_tests.darwin_process_audit_token(os.getpid())
        self.assertEqual(observed, expected)
        task_token.assert_called_once_with(99, os.getpid())
        socketpair.assert_not_called()

    def test_darwin_self_identity_falls_back_to_socketpair_peer_token(self) -> None:
        expected = darwin_direct_identity(os.getpid(), 8, 20).audit_token
        local, peer = mock.Mock(), mock.Mock()
        local.fileno.return_value = 91
        library = mock.Mock()
        library.mach_task_self.return_value = 99
        with mock.patch.object(
            run_xcode_tests, "LIBSYSTEM", library
        ), mock.patch.object(
            run_xcode_tests, "darwin_task_audit_token", return_value=None
        ), mock.patch.object(
            run_xcode_tests.socket, "socketpair", return_value=(local, peer)
        ) as socketpair, mock.patch.object(
            run_xcode_tests, "darwin_peer_audit_token", return_value=expected
        ) as peer_token:
            observed = run_xcode_tests.darwin_process_audit_token(os.getpid())
        self.assertEqual(observed, expected)
        socketpair.assert_called_once_with(socket.AF_UNIX, socket.SOCK_STREAM)
        peer_token.assert_called_once_with(91, os.getpid())
        local.close.assert_called_once_with()
        peer.close.assert_called_once_with()

    def test_darwin_self_identity_rejects_failed_socketpair_fallback(self) -> None:
        cases = (
            (None, None),
            (OSError("query failed"), None),
            (None, OSError("close failed")),
        )
        for query_result, close_error in cases:
            local, peer = mock.Mock(), mock.Mock()
            local.fileno.return_value = 91
            local.close.side_effect = close_error
            peer_effect = query_result if isinstance(query_result, OSError) else None
            with self.subTest(
                query_result=query_result, close_error=close_error
            ), mock.patch.object(
                run_xcode_tests, "darwin_task_audit_token", return_value=None
            ), mock.patch.object(
                run_xcode_tests.socket, "socketpair", return_value=(local, peer)
            ), mock.patch.object(
                run_xcode_tests,
                "darwin_peer_audit_token",
                side_effect=peer_effect,
                return_value=query_result,
            ):
                observed = run_xcode_tests.darwin_self_audit_token(os.getpid())
            self.assertIsNone(observed)
            local.close.assert_called_once_with()
            peer.close.assert_called_once_with()

    def test_darwin_self_identity_rejects_socketpair_creation_failure(self) -> None:
        with mock.patch.object(
            run_xcode_tests, "darwin_task_audit_token", return_value=None
        ), mock.patch.object(
            run_xcode_tests.socket,
            "socketpair",
            side_effect=OSError("socketpair unavailable"),
        ):
            observed = run_xcode_tests.darwin_self_audit_token(os.getpid())
        self.assertIsNone(observed)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin process identity")
    def test_darwin_wrapper_identity_survives_task_token_unavailability(self) -> None:
        with mock.patch.object(
            run_xcode_tests,
            "darwin_process_audit_token",
            side_effect=AssertionError("private token lookup used"),
        ) as private_token:
            identity = run_xcode_tests.direct_wrapper_process_identity(os.getpid())
        self.assertIsNotNone(identity)
        assert identity is not None
        self.assertEqual(identity.pid, os.getpid())
        self.assertIsNotNone(identity.audit_token)
        assert identity.audit_token is not None
        self.assertEqual(identity.audit_token[5], os.getpid())
        self.assertGreater(identity.audit_token[7], 0)
        private_token.assert_not_called()

    def test_darwin_task_audit_token_rejects_malformed_identity(self) -> None:
        cases = ((2223, 20, 8, 0), (2222, 0, 8, 0), (2222, 20, 7, 0), (2222, 20, 8, 5))
        for observed_pid, version, count, result in cases:
            library = mock.Mock()

            def read_token(_task: int, _flavor: int, values: object, size: object) -> int:
                token = ctypes.cast(
                    values, ctypes.POINTER(run_xcode_tests.AuditToken)
                ).contents
                token.values[5], token.values[7] = observed_pid, version
                size._obj.value = count  # type: ignore[attr-defined]
                return result

            library.task_info.side_effect = read_token
            with self.subTest(case=(observed_pid, version, count, result)), mock.patch.object(
                run_xcode_tests, "LIBSYSTEM", library
            ):
                self.assertIsNone(run_xcode_tests.darwin_task_audit_token(99, 2222))

    def test_stable_darwin_identity_rejects_process_or_exec_churn(self) -> None:
        original_token = darwin_direct_identity(2222, 10, 20).audit_token
        exec_token = darwin_direct_identity(2222, 10, 21).audit_token
        cases = (
            ("PID reuse", [10, 11], [original_token, original_token]),
            ("exec", [10, 10], [original_token, exec_token]),
        )
        for name, starts, tokens in cases:
            with self.subTest(name=name), mock.patch.object(
                run_xcode_tests,
                "darwin_process_start_abstime",
                side_effect=starts,
            ), mock.patch.object(
                run_xcode_tests, "darwin_process_audit_token", side_effect=tokens
            ):
                identity = run_xcode_tests.stable_darwin_process_identity(2222)
            self.assertIsNone(identity)

    def test_darwin_wrapper_identity_accepts_stable_birth_token_sample(self) -> None:
        expected = darwin_direct_identity(2222, 10, 20)
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "darwin_process_start_abstime",
            side_effect=[10, 10],
        ), mock.patch.object(
            run_xcode_tests,
            "unique_identifier_info",
            side_effect=[darwin_unique_info(30, 20), darwin_unique_info(30, 20)],
        ), mock.patch.object(
            run_xcode_tests, "darwin_process_audit_token"
        ) as private_token:
            identity = run_xcode_tests.direct_wrapper_process_identity(2222)
        self.assertEqual(identity, expected)
        private_token.assert_not_called()

    def test_darwin_wrapper_identity_rejects_birth_or_token_substitution(self) -> None:
        stable = darwin_unique_info(30, 20)
        cases = (
            ("start churn", [10, 11], [stable, stable]),
            ("unique ID churn", [10, 10], [stable, darwin_unique_info(31, 20)]),
            ("version churn", [10, 10], [stable, darwin_unique_info(30, 21)]),
            ("zero unique ID", [10, 10], [darwin_unique_info(0, 20)] * 2),
            ("zero version", [10, 10], [darwin_unique_info(30, 0)] * 2),
            ("missing sample", [10, 10], [stable, None]),
        )
        for name, starts, identifiers in cases:
            with self.subTest(name=name), mock.patch.object(
                run_xcode_tests, "LIBPROC", object()
            ), mock.patch.object(
                run_xcode_tests,
                "darwin_process_start_abstime",
                side_effect=starts,
            ), mock.patch.object(
                run_xcode_tests, "unique_identifier_info", side_effect=identifiers
            ):
                identity = run_xcode_tests.direct_wrapper_process_identity(2222)
            self.assertIsNone(identity)

    def test_stable_darwin_peer_identity_accepts_one_exec_transition(self) -> None:
        before_exec = darwin_direct_identity(2222, 10, 20)
        after_exec = darwin_direct_identity(2222, 10, 21)
        with mock.patch.object(
            run_xcode_tests,
            "darwin_process_start_abstime",
            side_effect=[10] * 6,
        ), mock.patch.object(
            run_xcode_tests,
            "darwin_peer_audit_token",
            side_effect=[before_exec.audit_token, after_exec.audit_token, after_exec.audit_token],
        ) as token:
            identity = run_xcode_tests.stable_darwin_peer_identity(91, 2222)
        self.assertEqual(identity, after_exec)
        self.assertEqual(token.call_count, 3)

    def test_stable_darwin_peer_identity_rejects_reuse_or_substitution(self) -> None:
        token = darwin_direct_identity(2222, 10, 20).audit_token
        cases = (
            ("PID reuse", [10, 10, 11, 11], [token, token]),
            ("peer substitution", [10, 10, 10, 10], [token, None]),
        )
        for name, starts, tokens in cases:
            with self.subTest(name=name), mock.patch.object(
                run_xcode_tests,
                "darwin_process_start_abstime",
                side_effect=starts,
            ), mock.patch.object(
                run_xcode_tests, "darwin_peer_audit_token", side_effect=tokens
            ):
                identity = run_xcode_tests.stable_darwin_peer_identity(91, 2222)
            self.assertIsNone(identity)

    def test_wrapper_peer_identity_retries_transient_sample(self) -> None:
        identity = darwin_direct_identity(2222, 10, 20)
        with mock.patch.object(
            run_xcode_tests,
            "stable_darwin_peer_identity",
            side_effect=[None, identity],
        ) as inspect, mock.patch.object(run_xcode_tests.time, "sleep"):
            current = run_xcode_tests.await_direct_wrapper_peer_identity(
                91, identity.pid, time.monotonic() + 1
            )
        self.assertEqual(current, identity)
        self.assertEqual(inspect.call_count, 2)

    def test_wrapper_peer_identity_does_not_accept_peer_eof(self) -> None:
        with mock.patch.object(
            run_xcode_tests,
            "stable_darwin_peer_identity",
            return_value=None,
        ), mock.patch.object(
            run_xcode_tests, "direct_peer_closed", return_value=True
        ) as closed:
            current = run_xcode_tests.await_direct_wrapper_peer_identity(
                91, 2222, time.monotonic() + 0.02
            )
        self.assertIsNone(current)
        closed.assert_called_once_with(91)

    def test_wrapper_peer_identity_reserves_completion_after_slow_sample(self) -> None:
        sample_deadlines: list[float] = []

        def expire_after_sample(
            operation: Callable[[], object], deadline: float, timeout_message: str
        ) -> object:
            sample_deadlines.append(deadline)
            operation()
            raise run_xcode_tests.OperationDeadlineExpired(timeout_message)

        outer_deadline = time.monotonic() + 1
        with mock.patch.object(
            run_xcode_tests,
            "stable_darwin_peer_identity",
            return_value=None,
        ) as inspect, mock.patch.object(
            run_xcode_tests, "direct_peer_closed", return_value=True
        ) as closed, mock.patch.object(
            run_xcode_tests, "deadline_call", side_effect=expire_after_sample
        ):
            current = run_xcode_tests.await_direct_wrapper_peer_identity(
                91, 2222, outer_deadline
            )
        self.assertIsNone(current)
        self.assertEqual(inspect.call_count, 1)
        closed.assert_not_called()
        self.assertEqual(len(sample_deadlines), 1)
        self.assertAlmostEqual(
            outer_deadline - sample_deadlines[0],
            run_xcode_tests.PEER_IDENTITY_COMPLETION_RESERVE_SECONDS,
            delta=0.000001,
        )

    def test_wrapper_peer_identity_avoids_outer_deadline_worker(self) -> None:
        timeout_messages = []
        original_deadline_call = run_xcode_tests.deadline_call

        def record_deadline_call(operation, deadline, timeout_message):
            timeout_messages.append(timeout_message)
            return original_deadline_call(operation, deadline, timeout_message)

        with mock.patch.object(
            run_xcode_tests, "deadline_call", side_effect=record_deadline_call
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=None
        ):
            current = run_xcode_tests.await_direct_wrapper_peer_identity(
                91, 2222, time.monotonic() + 0.02
            )
        self.assertIsNone(current)
        self.assertNotIn("direct wrapper identity deadline expired", timeout_messages)
        self.assertIn("direct wrapper identity sample deadline expired", timeout_messages)

    def test_wrapper_peer_identity_preserves_expired_deadline_error(self) -> None:
        with mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity"
        ) as inspect, self.assertRaisesRegex(
            run_xcode_tests.OperationDeadlineExpired,
            "direct wrapper identity deadline expired",
        ):
            run_xcode_tests.await_direct_wrapper_peer_identity(
                91, 2222, time.monotonic() - 1
            )
        inspect.assert_not_called()

    def test_wrapper_peer_identity_bounds_stalled_sample(self) -> None:
        release = threading.Event()
        finished = threading.Event()

        def stalled_identity(*_arguments: object) -> None:
            release.wait(1)
            finished.set()

        try:
            with mock.patch.object(
                run_xcode_tests,
                "stable_darwin_peer_identity",
                side_effect=stalled_identity,
            ) as inspect, mock.patch.object(
                run_xcode_tests, "direct_peer_closed", return_value=True
            ) as closed:
                current = run_xcode_tests.await_direct_wrapper_peer_identity(
                    91, 2222, time.monotonic() + 0.1
                )
            self.assertIsNone(current)
            self.assertEqual(inspect.call_count, 1)
            closed.assert_not_called()
        finally:
            release.set()
        self.assertTrue(finished.wait(1))

    def test_stable_darwin_peer_identity_rejects_missing_descriptor(self) -> None:
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError,
            "direct peer descriptor unavailable",
        ):
            run_xcode_tests.stable_darwin_peer_identity(-1, 2222)

    def test_darwin_process_audit_token_rejects_port_cleanup_failure(self) -> None:
        token = darwin_direct_identity(2222, 10, 20).audit_token
        library = mock.Mock()
        library.mach_task_self.return_value = 7

        def name_task(_self: int, _pid: int, pointer: object) -> int:
            pointer._obj.value = 99  # type: ignore[attr-defined]
            return 0

        library.task_name_for_pid.side_effect = name_task
        library.mach_port_deallocate.return_value = 5
        with mock.patch.object(run_xcode_tests, "LIBSYSTEM", library), mock.patch.object(
            run_xcode_tests, "darwin_task_audit_token", return_value=token
        ):
            observed = run_xcode_tests.darwin_process_audit_token(2222)
        self.assertIsNone(observed)
        library.mach_port_deallocate.assert_called_once_with(7, 99)

    def test_darwin_process_audit_token_cleans_up_after_query_error(self) -> None:
        library = mock.Mock()
        library.mach_task_self.return_value = 7

        def name_task(_self: int, _pid: int, pointer: object) -> int:
            pointer._obj.value = 99  # type: ignore[attr-defined]
            return 0

        library.task_name_for_pid.side_effect = name_task
        library.mach_port_deallocate.return_value = 0
        with mock.patch.object(run_xcode_tests, "LIBSYSTEM", library), mock.patch.object(
            run_xcode_tests, "darwin_task_audit_token", side_effect=RuntimeError("query")
        ):
            with self.assertRaisesRegex(RuntimeError, "query"):
                run_xcode_tests.darwin_process_audit_token(2222)
        library.mach_port_deallocate.assert_called_once_with(7, 99)

    def test_darwin_ancestry_rejects_stale_private_exec_version(self) -> None:
        info = run_xcode_tests.ProcUniqueIdentifierInfo()
        info.p_uniqueid = 77
        info.p_idversion = 20
        current = darwin_direct_identity(2222, 10, 21)
        with mock.patch.object(
            run_xcode_tests, "unique_identifier_info", return_value=info
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_process_identity", return_value=current
        ):
            record = run_xcode_tests.stable_darwin_direct_ancestry(2222)
        self.assertIsNone(record)

    def test_darwin_ancestry_rejects_private_pid_reuse(self) -> None:
        first = run_xcode_tests.ProcUniqueIdentifierInfo()
        first.p_uniqueid, first.p_idversion = 77, 20
        second = run_xcode_tests.ProcUniqueIdentifierInfo()
        second.p_uniqueid, second.p_idversion = 78, 20
        current = darwin_direct_identity(2222, 10, 20)
        with mock.patch.object(
            run_xcode_tests, "unique_identifier_info", side_effect=[first, second]
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_process_identity", return_value=current
        ):
            record = run_xcode_tests.stable_darwin_direct_ancestry(2222)
        self.assertIsNone(record)

    def test_darwin_target_identity_uses_owned_process_not_private_record(self) -> None:
        wrapper = darwin_direct_identity(1111, 10, 20)
        target = darwin_direct_identity(2222, 30, 40)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        process.poll.return_value = None
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            side_effect=[wrapper, wrapper],
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=target
        ), mock.patch.object(run_xcode_tests, "direct_process_record") as private:
            observed = run_xcode_tests.direct_target_identity(process, wrapper, 91)
        self.assertEqual(observed, target)
        private.assert_not_called()

    def test_darwin_target_identity_accepts_wrapper_exec_convergence(self) -> None:
        wrapper = darwin_direct_identity(1111, 10, 20)
        converged = darwin_direct_identity(1111, 10, 21)
        target = darwin_direct_identity(2222, 30, 40)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        process.poll.return_value = None
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            side_effect=[converged, converged],
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=target
        ):
            observed = run_xcode_tests.direct_target_identity(process, wrapper, 91)
        self.assertEqual(observed, target)

    def test_darwin_target_identity_rejects_wrapper_birth_substitution(self) -> None:
        wrapper = darwin_direct_identity(1111, 10, 20)
        replacement = darwin_direct_identity(1111, 11, 21)
        target = darwin_direct_identity(2222, 30, 40)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = target.pid
        process.poll.return_value = None
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "direct_process_identity", return_value=replacement
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=target
        ) as peer:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "direct wrapper identity changed",
            ):
                run_xcode_tests.direct_target_identity(process, wrapper, 91)
        peer.assert_not_called()

    def test_darwin_target_identity_rejects_exec_during_binding(self) -> None:
        wrapper = darwin_direct_identity(1111, 10, 20)
        before_exec = darwin_direct_identity(2222, 30, 40)
        after_exec = darwin_direct_identity(2222, 30, 41)
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = before_exec.pid
        process.poll.return_value = None
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            return_value=wrapper,
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=None
        ):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "direct target ancestry unavailable",
            ):
                run_xcode_tests.direct_target_identity(process, wrapper, 91)

    def test_darwin_direct_signal_rechecks_connected_peer(self) -> None:
        identity = darwin_direct_identity(2222, 30, 40)
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "signal_audit_token", side_effect=[False, True]
        ) as send, mock.patch.object(
            run_xcode_tests, "bounded_peer_process_identity", return_value=identity
        ) as inspect, mock.patch.object(
            run_xcode_tests, "bounded_process_identity"
        ) as task_identity:
            self.assertTrue(
                run_xcode_tests.signal_direct_identity(
                    identity, signal.SIGTERM, time.monotonic() + 1, 91
                )
            )
        inspect.assert_called_once()
        task_identity.assert_not_called()
        self.assertEqual(send.call_count, 2)

    def test_darwin_peer_binding_accepts_same_process_exec_transition(self) -> None:
        before_exec = darwin_direct_identity(2222, 30, 40)
        after_exec = darwin_direct_identity(2222, 30, 41)
        peer = mock.Mock()
        peer.fileno.return_value = 92
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=peer
        ), mock.patch.object(
            run_xcode_tests,
            "stable_darwin_peer_identity",
            side_effect=[None, after_exec],
        ) as inspect, mock.patch.object(
            run_xcode_tests, "direct_peer_closed", return_value=False
        ), mock.patch.object(
            run_xcode_tests.time, "sleep"
        ) as sleep, mock.patch.object(run_xcode_tests.os, "close") as close:
            descriptor = run_xcode_tests.bind_direct_peer_identity(
                91, Path("target.sock"), before_exec, time.monotonic() + 1
            )
        self.assertIs(descriptor, peer)
        peer.close.assert_not_called()
        close.assert_called_once_with(91)
        self.assertEqual(inspect.call_count, 2)
        sleep.assert_called_once()

    def test_darwin_wrapper_binding_closes_listener_after_exact_peer(self) -> None:
        identity = darwin_direct_identity(2222, 30, 40)
        peer = mock.Mock()
        peer.fileno.return_value = 92
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=peer
        ), mock.patch.object(
            run_xcode_tests,
            "await_direct_wrapper_peer_identity",
            return_value=identity,
        ) as inspect, mock.patch.object(run_xcode_tests.os, "close") as close:
            descriptor, observed = run_xcode_tests.bind_direct_wrapper_peer(
                91, Path("wrapper.sock"), identity.pid, time.monotonic() + 1
            )
        self.assertIs(descriptor, peer)
        peer.close.assert_not_called()
        self.assertEqual(observed, identity)
        inspect.assert_called_once_with(92, identity.pid, mock.ANY)
        close.assert_called_once_with(91)

    def test_darwin_target_binding_interrupt_closes_peer_once(self) -> None:
        primary = SystemExit("target authentication interrupted")
        identity = darwin_direct_identity(2222, 30, 40)
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "await_peer_identity_matching_wrapper", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaises(SystemExit) as raised:
                run_xcode_tests.bind_direct_peer_identity(
                    91, Path("target.sock"), identity, time.monotonic() + 1
                )
        self.assertIs(raised.exception, primary)
        close.assert_called_once_with(92)

    def test_darwin_target_binding_preserves_interrupt_on_close_failure(self) -> None:
        primary = KeyboardInterrupt("target authentication interrupted")
        cleanup = SystemExit("target peer close interrupted")
        identity = darwin_direct_identity(2222, 30, 40)
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "await_peer_identity_matching_wrapper", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=cleanup) as close:
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.bind_direct_peer_identity(
                    91, Path("target.sock"), identity, time.monotonic() + 1
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(
            str(primary).splitlines()[0], "target authentication interrupted"
        )
        self.assertIn(
            "peer close failed: target peer close interrupted",
            exception_evidence(primary),
        )
        close.assert_called_once_with(92)

    def test_darwin_target_listener_interrupt_closes_accepted_peer_once(self) -> None:
        primary = KeyboardInterrupt("target listener close interrupted")
        identity = darwin_direct_identity(2222, 30, 40)
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "await_peer_identity_matching_wrapper", return_value=identity
        ), mock.patch.object(
            run_xcode_tests.os, "close", side_effect=[primary, None]
        ) as close:
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.bind_direct_peer_identity(
                    91, Path("target.sock"), identity, time.monotonic() + 1
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(close.call_args_list, [mock.call(91), mock.call(92)])

    def test_darwin_wrapper_binding_interrupt_closes_peer_once(self) -> None:
        primary = SystemExit("wrapper authentication interrupted")
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "await_direct_wrapper_peer_identity", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaises(SystemExit) as raised:
                run_xcode_tests.bind_direct_wrapper_peer(
                    91, Path("wrapper.sock"), 2222, time.monotonic() + 1
                )
        self.assertIs(raised.exception, primary)
        close.assert_called_once_with(92)

    def test_darwin_wrapper_binding_preserves_interrupt_on_close_failure(self) -> None:
        primary = KeyboardInterrupt("wrapper authentication interrupted")
        cleanup = SystemExit("wrapper peer close interrupted")
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "await_direct_wrapper_peer_identity", side_effect=primary
        ), mock.patch.object(run_xcode_tests.os, "close", side_effect=cleanup) as close:
            with self.assertRaises(KeyboardInterrupt) as raised:
                run_xcode_tests.bind_direct_wrapper_peer(
                    91, Path("wrapper.sock"), 2222, time.monotonic() + 1
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(
            str(primary).splitlines()[0], "wrapper authentication interrupted"
        )
        self.assertIn(
            "peer close failed: wrapper peer close interrupted",
            exception_evidence(primary),
        )
        close.assert_called_once_with(92)

    def test_darwin_wrapper_listener_interrupt_closes_accepted_peer_once(self) -> None:
        primary = SystemExit("wrapper listener close interrupted")
        identity = darwin_direct_identity(2222, 30, 40)
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "await_direct_wrapper_peer_identity", return_value=identity
        ), mock.patch.object(
            run_xcode_tests.os, "close", side_effect=[primary, None]
        ) as close:
            with self.assertRaises(SystemExit) as raised:
                run_xcode_tests.bind_direct_wrapper_peer(
                    91, Path("wrapper.sock"), identity.pid, time.monotonic() + 1
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(close.call_args_list, [mock.call(91), mock.call(92)])

    def test_darwin_peer_binding_rejects_stable_wrong_process(self) -> None:
        reported = darwin_direct_identity(2222, 30, 40)
        replacement = darwin_direct_identity(2222, 31, 40)
        test_thread = threading.get_ident()
        real_sleep = time.sleep
        current_thread_sleeps: list[float] = []

        def thread_filtered_sleep(seconds: float) -> None:
            if threading.get_ident() == test_thread:
                current_thread_sleeps.append(seconds)
            else:
                real_sleep(seconds)

        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=replacement
        ) as inspect, mock.patch.object(
            run_xcode_tests.time, "sleep", side_effect=thread_filtered_sleep
        ), mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "forged direct peer identity",
            ):
                run_xcode_tests.bind_direct_peer_identity(
                    91, Path("target.sock"), reported, time.monotonic() + 1
                )
        inspect.assert_called_once_with(92, reported.pid)
        self.assertEqual(current_thread_sleeps, [])
        self.assertEqual(close.call_args_list, [mock.call(92)])

    def test_darwin_peer_binding_closes_real_peer_after_identity_timeout(self) -> None:
        identity = darwin_direct_identity(2222, 30, 40)
        entered = threading.Event()
        release = threading.Event()
        accepted: list[int] = []

        def stalled_identity(descriptor: int, _pid: int) -> None:
            accepted.append(descriptor)
            entered.set()
            release.wait(1)

        with tempfile.TemporaryDirectory() as directory:
            socket_path = Path(directory) / "peer.sock"
            listener = run_xcode_tests.open_direct_listener(socket_path)
            peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            peer.connect(str(socket_path))
            try:
                with mock.patch.object(
                    run_xcode_tests,
                    "stable_darwin_peer_identity",
                    side_effect=stalled_identity,
                ):
                    with self.assertRaisesRegex(
                        run_xcode_tests.OperationDeadlineExpired,
                        "direct process identity deadline expired",
                    ):
                        run_xcode_tests.bind_direct_peer_identity(
                            listener.fileno(),
                            socket_path,
                            identity,
                            time.monotonic() + 0.02,
                        )
                self.assertTrue(entered.is_set())
                with self.assertRaises(OSError):
                    os.fstat(accepted[0])
            finally:
                release.set()
                peer.close()
                listener.close()

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_peer_identity_tracks_real_socket_across_exec(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            socket_path = Path(directory) / "peer.sock"
            listener = run_xcode_tests.open_direct_listener(socket_path)
            gate_read, gate_write = os.pipe()
            process = spawn_execing_socket_peer(socket_path, gate_read)
            os.close(gate_read)
            peer_owner: run_xcode_tests.DirectPeer = -1
            peer_descriptor = -1
            try:
                deadline = time.monotonic() + 5
                peer_owner = run_xcode_tests.accept_direct_peer(
                    listener.fileno(), deadline
                )
                peer_descriptor = run_xcode_tests.direct_descriptor(peer_owner)
                listener.close()
                self.assertIsNone(
                    run_xcode_tests.stable_darwin_peer_identity(
                        peer_descriptor, os.getpid()
                    )
                )
                before_exec = run_xcode_tests.bounded_peer_process_identity(
                    peer_descriptor, process.pid, deadline
                )
                self.assertIsNotNone(before_exec)
                os.write(gate_write, b"1")
                os.close(gate_write)
                gate_write = -1
                ready, _, _ = select.select(
                    [peer_descriptor], [], [], run_xcode_tests.bounded_wait(deadline, 5)
                )
                self.assertEqual(ready, [peer_descriptor])
                self.assertEqual(os.read(peer_descriptor, 1), b"x")
                after_exec = run_xcode_tests.bounded_peer_process_identity(
                    peer_descriptor, process.pid, deadline
                )
                self.assertIsNotNone(after_exec)
                self.assertTrue(run_xcode_tests.same_direct_process(before_exec, after_exec))
                self.assertNotEqual(before_exec.audit_token, after_exec.audit_token)
            finally:
                listener.close()
                run_xcode_tests.close_direct_peer_owner(
                    peer_owner, None, "direct peer close failed"
                )
                if gate_write >= 0:
                    os.close(gate_write)
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=5)

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_direct_protocol_accepts_rapid_exec_generations(self) -> None:
        source = (
            "import os,sys; source=sys.argv[1]; remaining=int(sys.argv[2]); "
            "os.execv(sys.executable,[sys.executable,'-c',source,source,"
            "str(remaining-1)]) if remaining else print('DONE')"
        )
        command = [sys.executable, "-c", source, source, "40"]
        deadline = time.monotonic() + 15
        outcome = run_xcode_tests.direct_lifecycle_process(command, 10, deadline)
        self.assertEqual(outcome.returncode, 0)
        self.assertEqual(outcome.stdout, "DONE\n")

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_short_lived_launchctl_helpers_converge_repeatedly(self) -> None:
        with mock.patch.object(run_xcode_tests, "LAUNCHCTL", sys.executable):
            for iteration in range(40):
                with self.subTest(iteration=iteration):
                    result = run_xcode_tests.launchctl_run(
                        ["-c", "raise SystemExit(7)"], launchctl_test_deadline(4), 2
                    )
                    self.assertEqual(result.returncode, 7)

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_direct_wrapper_exits_when_parent_is_killed(self) -> None:
        apple_root = Path(run_xcode_tests.__file__).resolve().parents[1]
        source = textwrap.dedent(DIRECT_ORPHAN_PARENT_SOURCE)
        identities: list[run_xcode_tests.ProcessIdentity | None] = []
        launched: dict[str, object] = {}
        with tempfile.TemporaryFile() as stderr:
            parent = subprocess.Popen(
                [sys.executable, "-c", source, str(apple_root), *DESCENDANT_SLEEP_TARGET],
                stdout=subprocess.PIPE,
                stderr=stderr,
            )
            try:
                assert parent.stdout is not None
                try:
                    launched = read_json_line(parent.stdout, 15)
                except AssertionError as error:
                    parent.kill()
                    parent.wait()
                    stderr.seek(0)
                    detail = stderr.read().decode(errors="replace")
                    raise AssertionError(f"{error}: {detail}") from None
                for key in ("wrapper", "target", "sleeper"):
                    pid = int(str(launched[key]))
                    identities.append(run_xcode_tests.direct_process_identity(pid))
                self.assertNotIn(None, identities)
                parent.kill()
                parent.wait()
                for identity in identities:
                    assert identity is not None
                    self.assertTrue(
                        wait_for_identity_exit(identity, DIRECT_RELEASE_SECONDS),
                        f"orphaned direct process {identity.pid} kept running",
                    )
            finally:
                parent.kill()
                parent.wait()
                if parent.stdout is not None:
                    parent.stdout.close()
                for identity in identities:
                    kill_live_identity(identity)
                if "root" in launched:
                    shutil.rmtree(str(launched["root"]), ignore_errors=True)

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_direct_wrapper_exits_when_control_socket_closes(self) -> None:
        deadline = time.monotonic() + 10
        job = run_xcode_tests.spawn_direct_job(READY_SLEEP_TARGET, deadline)
        target: run_xcode_tests.ProcessIdentity | None = None
        try:
            target = await_ready_direct_target(job, deadline)
            run_xcode_tests.close_direct_channel(job.channel)
            self.assert_process_exits(job.process, DIRECT_RELEASE_SECONDS)
            self.assertTrue(wait_for_identity_exit(target, DIRECT_RELEASE_SECONDS))
        finally:
            reap_direct_job_leftovers(job, target)

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_direct_wrapper_does_not_ignore_sigterm(self) -> None:
        deadline = time.monotonic() + 10
        job = run_xcode_tests.spawn_direct_job(READY_SLEEP_TARGET, deadline)
        target: run_xcode_tests.ProcessIdentity | None = None
        try:
            target = await_ready_direct_target(job, deadline)
            job.process.send_signal(signal.SIGTERM)
            self.assert_process_exits(job.process, DIRECT_RELEASE_SECONDS)
            self.assertEqual(job.process.returncode, -signal.SIGTERM)
            # The traced target dies with its tracer, so SIGTERM leaks nothing.
            self.assertTrue(wait_for_identity_exit(target, DIRECT_RELEASE_SECONDS))
        finally:
            reap_direct_job_leftovers(job, target)

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_direct_wrapper_without_control_socket_exits(self) -> None:
        # A parent that dies before its wrapper connects leaves no listener;
        # HEAD parked such a wrapper in signal.pause() forever. The runner may
        # also leave its socket files behind, as with orphaned PID 250: then
        # connect() is refused instead of finding no file.
        for stale_sockets, connect_error in (
            ((), FileNotFoundError),
            (("w.sock", "tp.sock"), ConnectionRefusedError),
        ):
            with self.subTest(
                stale_sockets=stale_sockets
            ), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                for name in stale_sockets:
                    # Closing a bound socket keeps its file without a listener.
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                        listener.bind(str(root / name))
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
                    with self.assertRaises(connect_error):
                        probe.connect(str(root / "w.sock"))
                wrapper, parent_ends = start_bare_direct_wrapper(root)
                try:
                    self.assert_process_exits(wrapper, DIRECT_RELEASE_SECONDS)
                    self.assertEqual(
                        wrapper.returncode, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
                    )
                finally:
                    stop_bare_direct_wrapper(wrapper, parent_ends)

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_failed_direct_wrapper_waits_until_control_socket_closes(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(root / "w.sock"))
            listener.listen(1)
            wrapper, parent_ends = start_bare_direct_wrapper(root)
            try:
                key = b"k" * run_xcode_tests.DIRECT_CHANNEL_KEY_BYTES
                os.write(parent_ends["key"], key)
                os.close(parent_ends.pop("acknowledgement"))
                self.assertTrue(
                    await_pipe_content(
                        parent_ends["event"], b'"event":"error"', DIRECT_RELEASE_SECONDS
                    )
                )
                with self.assertRaises(
                    subprocess.TimeoutExpired, msg="failed wrapper must wait for its parent"
                ):
                    wrapper.wait(timeout=FAILED_WRAPPER_HOLD_SECONDS)
                listener.close()
                self.assert_process_exits(wrapper, DIRECT_RELEASE_SECONDS)
                self.assertEqual(
                    wrapper.returncode, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
                )
            finally:
                listener.close()
                stop_bare_direct_wrapper(wrapper, parent_ends)

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_direct_escalation_reaches_sigterm_and_cleans_descendant(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as directory:
            pid_path = Path(directory) / "termination-child.pid"
            source = """
                import os, pathlib, signal, subprocess, sys, time
                signal.signal(signal.SIGINT, signal.SIG_IGN)
                def terminate(*_):
                    child = subprocess.Popen(
                        [sys.executable, "-c", "import time; time.sleep(30)"],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                    )
                    pathlib.Path(sys.argv[1]).write_text(str(child.pid))
                    os._exit(7)
                signal.signal(signal.SIGTERM, terminate)
                print("READY", flush=True)
                time.sleep(30)
            """
            command = [sys.executable, "-c", textwrap.dedent(source), str(pid_path)]
            deadline = time.monotonic() + 10
            job = run_xcode_tests.spawn_direct_job(command, deadline)
            try:
                await_ready_direct_target(job, deadline)
                run_xcode_tests.cleanup_direct_job(job, deadline, True)
                # The forced wrapper exit, not an escalation signal, ended it.
                self.assertEqual(job.process.returncode, -signal.SIGKILL)
                child_pid = int(pid_path.read_text(encoding="utf-8"))
            finally:
                reap_direct_job_leftovers(job, None)
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    @unittest.skipUnless(
        sys.platform == "darwin" and run_xcode_tests.LIBPROC is not None,
        "requires Darwin peer audit tokens",
    )
    def test_darwin_wrapper_peer_binding_survives_real_exec_stress(self) -> None:
        for iteration in range(40):
            with self.subTest(iteration=iteration):
                accepted, current = exercise_real_wrapper_peer_binding()
                self.assertTrue(run_xcode_tests.same_direct_process(accepted, current))
                self.assertNotEqual(accepted.audit_token, current.audit_token)

    def test_wrapper_handshake_accepts_parent_bound_peer_identity(self) -> None:
        current = darwin_direct_identity(2222, 10, 20)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper_listener=91,
            wrapper_socket_path=Path("wrapper.sock"),
            peer_identity_required=True,
            wrapper_ready=True,
        )
        process = mock.Mock(spec=subprocess.Popen)
        process.pid = current.pid
        with mock.patch.object(
            run_xcode_tests, "pump_direct_channel"
        ), mock.patch.object(
            run_xcode_tests,
            "bind_direct_wrapper_peer",
            return_value=(92, current),
        ) as bind:
            observed = run_xcode_tests.await_direct_identity(channel, process, None)
        self.assertEqual(observed, current)
        self.assertEqual(channel.wrapper, current)
        self.assertEqual(channel.wrapper_peer, 92)
        self.assertEqual(channel.wrapper_listener, -1)
        bind.assert_called_once_with(91, Path("wrapper.sock"), current.pid, mock.ANY)

    def test_slow_host_delayed_wrapper_ready_still_succeeds(self) -> None:
        current = darwin_direct_identity(2222, 10, 20)
        channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper_listener=91,
            wrapper_socket_path=Path("wrapper.sock"),
            peer_identity_required=True,
        )
        process = mock.Mock(spec=subprocess.Popen)
        process.pid, process.poll.return_value = current.pid, None
        clock, bind_deadlines = [100.0], []

        def delayed_pump(target: object, _deadline: float) -> None:
            assert isinstance(target, run_xcode_tests.DirectChannel)
            if not target.wrapper_ready:
                clock[0] += 15.0
                target.wrapper_ready = True

        def record_bind(_l: object, _p: object, _pid: int, by: float) -> object:
            bind_deadlines.append(by)
            return 92, current

        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(
            run_xcode_tests.time, "sleep", side_effect=lambda s: clock.__setitem__(0, clock[0] + s)
        ), mock.patch.object(
            run_xcode_tests, "pump_direct_channel", side_effect=delayed_pump
        ), mock.patch.object(
            run_xcode_tests, "bind_direct_wrapper_peer", side_effect=record_bind
        ):
            observed = run_xcode_tests.await_direct_identity(channel, process, None)
        self.assertEqual(observed, current)
        self.assertEqual(channel.wrapper, current)
        self.assertEqual(len(bind_deadlines), 1)
        self.assertGreater(bind_deadlines[0], 100.0 + 8.0)
        self.assertAlmostEqual(bind_deadlines[0], 115.0 + 30.0, delta=0.001)

    def test_slow_host_forged_and_silent_still_fail_closed(self) -> None:
        current = darwin_direct_identity(2222, 10, 20)
        forged = run_xcode_tests.SimulatorLifecycleError(
            "forged direct wrapper identity"
        )
        ready_channel = run_xcode_tests.DirectChannel(
            -1,
            b"key",
            wrapper_listener=91,
            wrapper_socket_path=Path("wrapper.sock"),
            peer_identity_required=True,
            wrapper_ready=True,
        )
        process = mock.Mock(spec=subprocess.Popen)
        process.pid, process.poll.return_value = current.pid, None
        with mock.patch.object(
            run_xcode_tests, "pump_direct_channel"
        ), mock.patch.object(
            run_xcode_tests, "bind_direct_wrapper_peer", side_effect=forged
        ):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "forged direct wrapper identity",
            ):
                run_xcode_tests.await_direct_identity(ready_channel, process, None)
        silent = run_xcode_tests.DirectChannel(
            -1, b"key", peer_identity_required=True
        )
        clock = [50.0]
        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(
            run_xcode_tests.time, "sleep", side_effect=lambda _s: clock.__setitem__(0, clock[0] + 5.0)
        ), mock.patch.object(
            run_xcode_tests, "pump_direct_channel"
        ):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "direct wrapper handshake timeout",
            ):
                run_xcode_tests.await_direct_identity(silent, process, None)

    def test_slow_host_identity_read_succeeds_and_forged_rejected(self) -> None:
        current = darwin_direct_identity(2222, 10, 20)
        forged = darwin_direct_identity(3333, 11, 21)
        self.assertEqual(run_xcode_tests.DIRECT_IDENTITY_READ_SECONDS, 30.0)
        with mock.patch.object(run_xcode_tests.time, "monotonic", return_value=1000.0):
            peer_by = run_xcode_tests.direct_message_deadline(None)
        self.assertAlmostEqual(peer_by, 1000.0 + 30.0)
        self.assertGreater(peer_by, 1000.0 + run_xcode_tests.CONTAINMENT_HANDSHAKE_SECONDS)
        self.assertGreater(10.0, run_xcode_tests.CONTAINMENT_HANDSHAKE_SECONDS)
        self.assertLess(10.0, run_xcode_tests.DIRECT_IDENTITY_READ_SECONDS)

        def slow_valid(_pid: int):
            time.sleep(2.0)
            return current

        with mock.patch.object(
            run_xcode_tests, "direct_process_identity", side_effect=slow_valid
        ):
            observed = run_xcode_tests.bounded_process_identity(
                2222, time.monotonic() + 30.0
            )
        self.assertEqual(observed, current)
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_peer_identity", return_value=forged
        ), mock.patch.object(run_xcode_tests.os, "close"):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "forged direct peer identity",
            ):
                run_xcode_tests.bind_direct_peer_identity(
                    91, Path("target.sock"), current, time.monotonic() + 30.0
                )

    def test_wrapper_binding_rejects_process_substitution(self) -> None:
        replacement = darwin_direct_identity(3333, 11, 21)
        with mock.patch.object(
            run_xcode_tests, "accept_direct_peer", return_value=92
        ), mock.patch.object(
            run_xcode_tests,
            "await_direct_wrapper_peer_identity",
            return_value=replacement,
        ) as inspect, mock.patch.object(run_xcode_tests.os, "close") as close:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "forged direct wrapper identity",
            ):
                run_xcode_tests.bind_direct_wrapper_peer(
                    91, Path("wrapper.sock"), 2222, time.monotonic() + 1
                )
        inspect.assert_called_once_with(92, 2222, mock.ANY)
        close.assert_called_once_with(92)

    def test_launchd_containment_rejects_identity_or_coalition_churn(self) -> None:
        original = run_xcode_tests.ProcessIdentity(2222, (10, 20))
        replacement = run_xcode_tests.ProcessIdentity(2222, (11, 20))
        cases = (
            ("identity", original, replacement, 77, 77),
            ("coalition", original, original, 77, 99),
        )
        for name, first, second, first_coalition, second_coalition in cases:
            with self.subTest(name=name), mock.patch.object(
                run_xcode_tests, "process_identity", side_effect=[first, second]
            ) as identities, mock.patch.object(
                run_xcode_tests,
                "resource_coalition_id",
                side_effect=[first_coalition, 88, second_coalition],
            ) as coalitions:
                result = run_xcode_tests.inspect_launchd_service_containment(2222)
            self.assertIsNone(result)
            self.assertEqual(identities.call_args_list, [mock.call(2222), mock.call(2222)])
            self.assertEqual(
                coalitions.call_args_list,
                [mock.call(2222), mock.call(os.getpid()), mock.call(2222)],
            )

    def test_bounded_child_census_rejects_reused_unrelated_pid(self) -> None:
        parent = run_xcode_tests.ProcessIdentity(1111, (10, 20))
        replacement = run_xcode_tests.ProcessIdentity(2222, (30, 40))

        def bounded_identity(
            pid: int, _deadline: float
        ) -> run_xcode_tests.ProcessIdentity:
            return parent if pid == parent.pid else replacement

        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests, "bounded_process_identity", side_effect=bounded_identity
        ), mock.patch.object(
            run_xcode_tests, "direct_child_process_ids", return_value=[replacement.pid]
        ), mock.patch.object(
            run_xcode_tests,
            "direct_process_record",
            return_value=(replacement, 9999),
        ):
            children = run_xcode_tests.bounded_direct_children(
                parent, time.monotonic() + 1
            )
        self.assertEqual(children, set())

    def test_pidfd_close_failure_attaches_to_primary_identity_error(self) -> None:
        identity = run_xcode_tests.ProcessIdentity(2222, (10, 20))
        primary = run_xcode_tests.SimulatorLifecycleError("identity inspection failed")
        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests.os, "pidfd_open", create=True, return_value=91
        ), mock.patch.object(
            run_xcode_tests, "current_direct_identity", side_effect=primary
        ), mock.patch.object(
            run_xcode_tests.signal, "pidfd_send_signal", create=True
        ) as send, mock.patch.object(
            run_xcode_tests.os, "close", side_effect=OSError("descriptor busy")
        ) as close:
            with self.assertRaises(
                run_xcode_tests.SimulatorLifecycleError
            ) as raised:
                run_xcode_tests.signal_direct_identity(
                    identity, signal.SIGTERM, time.monotonic() + 1
                )
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary), "identity inspection failed")
        self.assertIn(
            "Linux identity cleanup error: pidfd close failed: descriptor busy",
            exception_evidence(primary),
        )
        send.assert_not_called()
        close.assert_called_once_with(91)

    def test_pidfd_close_failure_fails_closed_after_successful_signal(self) -> None:
        identity = run_xcode_tests.ProcessIdentity(2222, (10, 20))
        close_error = OSError("descriptor busy")
        with mock.patch.object(run_xcode_tests, "LIBPROC", None), mock.patch.object(
            run_xcode_tests.os, "pidfd_open", create=True, return_value=91
        ), mock.patch.object(
            run_xcode_tests, "current_direct_identity", return_value=identity
        ), mock.patch.object(
            run_xcode_tests.signal, "pidfd_send_signal", create=True
        ) as send, mock.patch.object(
            run_xcode_tests.os, "close", side_effect=close_error
        ):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "Linux identity handle cleanup failed: descriptor busy",
            ) as raised:
                run_xcode_tests.signal_direct_identity(
                    identity, signal.SIGTERM, time.monotonic() + 1
                )
        self.assertIs(raised.exception.__cause__, close_error)
        send.assert_called_once_with(91, signal.SIGTERM, None, 0)

    def test_direct_darwin_pid_census_has_hard_deadline(self) -> None:
        entered = threading.Event()
        release = threading.Event()

        def stalled_census(*_args: object) -> list[int]:
            entered.set()
            release.wait(1)
            return []

        deadline = time.monotonic() + 0.02
        try:
            with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
                run_xcode_tests, "all_process_ids", side_effect=stalled_census
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "Darwin process census deadline expired",
                ):
                    run_xcode_tests.inspect_darwin_direct_descendants(set(), deadline)
            self.assertTrue(entered.is_set())
        finally:
            release.set()

    def test_direct_darwin_marker_census_has_hard_deadline(self) -> None:
        entered = threading.Event()
        release = threading.Event()

        def stalled_census(*_args: object) -> list[int]:
            entered.set()
            release.wait(1)
            return []

        deadline = time.monotonic() + 0.02
        try:
            with mock.patch.object(
                run_xcode_tests, "all_process_ids", side_effect=stalled_census
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "direct Darwin marker census deadline expired",
                ):
                    run_xcode_tests.inspect_marked_darwin_processes("marker", deadline)
            self.assertTrue(entered.is_set())
        finally:
            release.set()

    def test_darwin_marker_census_retains_hit_before_later_stall(self) -> None:
        descendant = darwin_direct_identity(901, 11, 7100841)
        observed: set[run_xcode_tests.ProcessIdentity] = set()
        entered = threading.Event()
        release = threading.Event()

        def inspect(pid: int, _marker: bytes) -> run_xcode_tests.ProcessIdentity | None:
            if pid == descendant.pid:
                return descendant
            entered.set()
            release.wait(1)
            return None

        deadline = time.monotonic() + 0.02
        try:
            with mock.patch.object(
                run_xcode_tests, "all_process_ids", return_value=[descendant.pid, 902]
            ), mock.patch.object(
                run_xcode_tests, "marked_darwin_process_identity", side_effect=inspect
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "direct Darwin marker census deadline expired",
                ):
                    run_xcode_tests.inspect_marked_darwin_processes(
                        "marker", deadline, observed
                    )
            self.assertTrue(entered.is_set())
            self.assertEqual(observed, {descendant})
        finally:
            release.set()

    def test_partial_marker_cleanup_census_retains_and_signals_hit(self) -> None:
        job = direct_job(Path("/tmp/partial-marker-cleanup"), "marker")
        descendant = darwin_direct_identity(901, 11, 7100841)
        errors: list[str] = []
        clock = [0.0]

        def partial_census(
            marker: str,
            deadline: float,
            observed: set[run_xcode_tests.ProcessIdentity],
        ) -> set[run_xcode_tests.ProcessIdentity]:
            self.assertEqual((marker, deadline), ("marker", 1.0))
            observed.add(descendant)
            raise run_xcode_tests.OperationDeadlineExpired("marker census expired")

        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "bounded_direct_children", return_value=set()
        ), mock.patch.object(
            run_xcode_tests, "inspect_marked_darwin_processes", side_effect=partial_census
        ), mock.patch.object(
            run_xcode_tests, "signal_direct_identity", return_value=True
        ) as send, mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(
            run_xcode_tests.time,
            "sleep",
            side_effect=lambda _duration: clock.__setitem__(0, 1.0),
        ):
            run_xcode_tests.drain_direct_job(job, 1.0, errors)
        self.assertIn(descendant, job.channel.descendants)
        send.assert_called_once_with(descendant, signal.SIGKILL, 1.0)
        self.assertEqual(
            errors, ["marker census expired", "direct process cleanup incomplete"]
        )

    def test_darwin_environment_marker_requires_exact_entry(self) -> None:
        integer_size = ctypes.sizeof(ctypes.c_int)
        arguments = (
            (2).to_bytes(integer_size, sys.byteorder, signed=True)
            + b"/bin/tool\0\0tool\0argument\0A=1\0"
            + b"POMODOROUGH_DIRECT_JOB=marker\0"
            + b"LOOK=POMODOROUGH_DIRECT_JOB=marker\0\0"
        )
        entries = run_xcode_tests.darwin_environment_entries(arguments)
        self.assertEqual(
            entries,
            {
                b"A=1",
                b"POMODOROUGH_DIRECT_JOB=marker",
                b"LOOK=POMODOROUGH_DIRECT_JOB=marker",
            },
        )
        self.assertNotIn(b"POMODOROUGH_DIRECT_JOB=missing", entries or set())

    def test_darwin_marker_requires_stable_process_identity(self) -> None:
        identity = darwin_direct_identity(900, 10, 7100840)
        marker = b"POMODOROUGH_DIRECT_JOB=marker"
        arguments = (
            (1).to_bytes(ctypes.sizeof(ctypes.c_int), sys.byteorder, signed=True)
            + b"/bin/tool\0\0tool\0"
            + marker
            + b"\0\0"
        )
        with mock.patch.object(
            run_xcode_tests, "direct_process_identity", side_effect=[identity, identity]
        ), mock.patch.object(
            run_xcode_tests, "darwin_process_arguments", return_value=arguments
        ):
            observed = run_xcode_tests.marked_darwin_process_identity(900, marker)
        self.assertEqual(observed, identity)

    def test_darwin_marker_accepts_same_process_after_exec(self) -> None:
        before_exec = darwin_direct_identity(900, 10, 7100837)
        after_exec = darwin_direct_identity(900, 10, 7100840)
        marker = b"POMODOROUGH_DIRECT_JOB=marker"
        arguments = (
            (1).to_bytes(ctypes.sizeof(ctypes.c_int), sys.byteorder, signed=True)
            + b"/bin/tool\0\0tool\0"
            + marker
            + b"\0\0"
        )
        with mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            side_effect=[before_exec, after_exec],
        ), mock.patch.object(
            run_xcode_tests, "darwin_process_arguments", return_value=arguments
        ):
            observed = run_xcode_tests.marked_darwin_process_identity(900, marker)
        self.assertEqual(observed, after_exec)

    def test_darwin_marker_rejects_process_identity_churn(self) -> None:
        original = darwin_direct_identity(900, 10, 7100840)
        replacement = darwin_direct_identity(900, 11, 7100841)
        marker = b"POMODOROUGH_DIRECT_JOB=marker"
        arguments = (
            (1).to_bytes(ctypes.sizeof(ctypes.c_int), sys.byteorder, signed=True)
            + b"/bin/tool\0\0tool\0"
            + marker
            + b"\0\0"
        )
        with mock.patch.object(
            run_xcode_tests,
            "direct_process_identity",
            side_effect=[original, replacement],
        ), mock.patch.object(
            run_xcode_tests, "darwin_process_arguments", return_value=arguments
        ):
            observed = run_xcode_tests.marked_darwin_process_identity(900, marker)
        self.assertIsNone(observed)

    def test_darwin_marker_rejects_environment_value_lookalike(self) -> None:
        identity = darwin_direct_identity(900, 10, 7100840)
        marker = b"POMODOROUGH_DIRECT_JOB=marker"
        arguments = (
            (1).to_bytes(ctypes.sizeof(ctypes.c_int), sys.byteorder, signed=True)
            + b"/bin/tool\0\0tool\0"
            + b"LOOK=POMODOROUGH_DIRECT_JOB=marker\0\0"
        )
        with mock.patch.object(
            run_xcode_tests, "direct_process_identity", return_value=identity
        ) as inspect, mock.patch.object(
            run_xcode_tests, "darwin_process_arguments", return_value=arguments
        ):
            observed = run_xcode_tests.marked_darwin_process_identity(900, marker)
        self.assertIsNone(observed)
        inspect.assert_called_once_with(900)

    def test_direct_darwin_identity_lookup_has_hard_deadline(self) -> None:
        entered = threading.Event()
        release = threading.Event()

        def stalled_identity(_pid: int) -> object:
            entered.set()
            release.wait(1)
            return None

        deadline = time.monotonic() + 0.02
        try:
            with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
                run_xcode_tests, "all_process_ids", return_value=[42]
            ), mock.patch.object(
                run_xcode_tests,
                "stable_darwin_direct_ancestry",
                side_effect=stalled_identity,
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "direct Darwin process census deadline expired",
                ):
                    run_xcode_tests.inspect_darwin_direct_descendants(set(), deadline)
            self.assertTrue(entered.is_set())
        finally:
            release.set()

    def test_direct_darwin_census_uses_single_deadline_worker(self) -> None:
        process_ids = list(range(1, 501))

        def bounded(
            operation: Callable[[], object], _deadline: float, _message: str
        ) -> object:
            return operation()

        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "all_process_ids", return_value=process_ids
        ), mock.patch.object(
            run_xcode_tests, "stable_darwin_direct_ancestry", return_value=None
        ) as inspect, mock.patch.object(
            run_xcode_tests, "deadline_call", side_effect=bounded
        ) as deadline_call, mock.patch.object(
            run_xcode_tests.time, "monotonic", return_value=0.0
        ):
            descendants = run_xcode_tests.inspect_darwin_direct_descendants(set(), 1.0)
        self.assertEqual(descendants, set())
        self.assertEqual(inspect.call_count, len(process_ids))
        deadline_call.assert_called_once()

    def test_direct_darwin_descendant_closure_is_complete_with_budget(self) -> None:
        root, process_ids, records, expected = darwin_descendant_fixture()
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "all_process_ids", return_value=process_ids
        ), mock.patch.object(
            run_xcode_tests,
            "stable_darwin_direct_ancestry",
            side_effect=lambda pid: records[pid],
        ), mock.patch.object(run_xcode_tests.time, "monotonic", return_value=0.0):
            descendants = run_xcode_tests.inspect_darwin_direct_descendants(
                {root}, 1.0
            )
        self.assertEqual(descendants, expected)

    def test_direct_darwin_descendant_closure_keeps_reparented_chain(self) -> None:
        def process_info(
            unique_id: int, id_version: int, original_parent_version: int
        ) -> run_xcode_tests.ProcUniqueIdentifierInfo:
            info = run_xcode_tests.ProcUniqueIdentifierInfo()
            info.p_uniqueid = unique_id
            info.p_puniqueid = 1
            info.p_idversion = id_version
            info.p_orig_ppidversion = original_parent_version
            return info

        root_token = [0] * 8
        root_token[5], root_token[7] = 900, 77
        root = run_xcode_tests.ProcessIdentity(900, (10, 0), tuple(root_token))
        infos = {
            901: process_info(11, 88, 77),
            902: process_info(12, 99, 88),
            903: process_info(13, 111, 66),
        }
        records = {
            pid: run_xcode_tests.DarwinDirectAncestry(
                darwin_direct_identity(pid, pid * 10, info.p_idversion),
                info.p_uniqueid,
                info.p_puniqueid,
                info.p_orig_ppidversion,
            )
            for pid, info in infos.items()
        }
        expected = {records[pid].identity for pid in (901, 902)}
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "all_process_ids", return_value=list(infos)
        ), mock.patch.object(
            run_xcode_tests,
            "stable_darwin_direct_ancestry",
            side_effect=lambda pid: records[pid],
        ), mock.patch.object(run_xcode_tests.time, "monotonic", return_value=0.0):
            descendants = run_xcode_tests.inspect_darwin_direct_descendants(
                {root}, 1.0
            )
        self.assertEqual(descendants, expected)

    def test_hosted_direct_census_uses_post_exec_target_version(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        pre_exec = darwin_direct_identity(900, 10, 7100837)
        post_exec = darwin_direct_identity(900, 10, 7100840)
        child_info = run_xcode_tests.ProcUniqueIdentifierInfo()
        child_info.p_uniqueid = 11
        child_info.p_puniqueid = 1
        child_info.p_idversion = 88
        child_info.p_orig_ppidversion = 7100840
        hosted_info = run_xcode_tests.ProcUniqueIdentifierInfo()
        hosted_info.p_uniqueid = 12
        hosted_info.p_puniqueid = 1
        hosted_info.p_idversion = 99
        hosted_info.p_orig_ppidversion = 88
        infos = {901: child_info, 902: hosted_info}
        channel = run_xcode_tests.DirectChannel(-1, b"key")
        for event, identity in (
            ("wrapper", wrapper),
            ("target", pre_exec),
            ("target-exec", post_exec),
        ):
            apply_authenticated_direct_payload(
                channel,
                {"event": event, "identity": run_xcode_tests.identity_payload(identity)},
            )
        job = run_xcode_tests.DirectJob(
            Path("/tmp/hosted-direct"), Path("/dev/null"), Path("/dev/null"),
            mock.Mock(spec=subprocess.Popen), wrapper, channel,
        )
        records = {
            pid: run_xcode_tests.DarwinDirectAncestry(
                darwin_direct_identity(pid, pid * 10, info.p_idversion),
                info.p_uniqueid,
                info.p_puniqueid,
                info.p_orig_ppidversion,
            )
            for pid, info in infos.items()
        }
        expected = {record.identity for record in records.values()}
        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "all_process_ids", return_value=list(infos)
        ), mock.patch.object(
            run_xcode_tests,
            "stable_darwin_direct_ancestry",
            side_effect=lambda pid: records[pid],
        ), mock.patch.object(
            run_xcode_tests, "bounded_direct_children", return_value=set()
        ), mock.patch.object(run_xcode_tests.time, "monotonic", return_value=0.0):
            self.assertEqual(
                run_xcode_tests.inspect_darwin_direct_descendants({pre_exec}, 1.0),
                set(),
            )
            descendants = run_xcode_tests.direct_descendant_census(job, 1.0)
        self.assertEqual(channel.target_identities, {pre_exec, post_exec})
        self.assertEqual(descendants, expected)

    def test_direct_darwin_descendant_closure_stops_on_expiring_clock(self) -> None:
        root, process_ids, records, _expected = darwin_descendant_fixture()
        clock_calls = 0

        def expiring_clock() -> float:
            nonlocal clock_calls
            clock_calls += 1
            return 1.0 if clock_calls >= 20 else 0.0

        with mock.patch.object(run_xcode_tests, "LIBPROC", object()), mock.patch.object(
            run_xcode_tests, "all_process_ids", return_value=process_ids
        ), mock.patch.object(
            run_xcode_tests,
            "stable_darwin_direct_ancestry",
            side_effect=lambda pid: records[pid],
        ), mock.patch.object(run_xcode_tests.time, "monotonic", expiring_clock):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "direct Darwin process census deadline expired",
            ):
                run_xcode_tests.inspect_darwin_direct_descendants({root}, 1.0)
        self.assertEqual(clock_calls, 20)

    def test_coalition_census_hard_deadline_bounds_all_pid_lookups(self) -> None:
        entered = threading.Event()
        release = threading.Event()

        def stalled_census(_coalition_id: int, _deadline: float) -> list[object]:
            entered.set()
            release.wait(1)
            return []

        started = time.monotonic()
        try:
            with mock.patch.object(
                run_xcode_tests,
                "inspect_coalition_members",
                side_effect=stalled_census,
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "census deadline expired",
                ):
                    run_xcode_tests.coalition_members(77, started + 0.02)
            self.assertTrue(entered.is_set())
            self.assertLess(time.monotonic() - started, 0.2)
        finally:
            release.set()

    def test_coalition_member_lookup_hard_deadline_precedes_signal(self) -> None:
        identity = run_xcode_tests.ProcessIdentity(2222, (10, 20))
        entered = threading.Event()
        release = threading.Event()

        def stalled_lookup(_pid: int, _coalition_id: int) -> None:
            entered.set()
            release.wait(1)

        started = time.monotonic()
        try:
            with mock.patch.object(
                run_xcode_tests, "coalition_members", return_value=[identity]
            ), mock.patch.object(
                run_xcode_tests,
                "inspect_coalition_member",
                side_effect=stalled_lookup,
            ), mock.patch.object(run_xcode_tests, "audit_token_signal_error") as send:
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "member lookup deadline expired",
                ):
                    run_xcode_tests.signal_coalition_members(
                        77, signal.SIGTERM, started + 0.02
                    )
            self.assertTrue(entered.is_set())
            self.assertLess(time.monotonic() - started, 0.2)
            send.assert_not_called()
        finally:
            release.set()

    def test_expired_coalition_census_fails_before_lookup(self) -> None:
        with mock.patch.object(
            run_xcode_tests, "inspect_coalition_members"
        ) as inspect:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "census deadline expired"
            ):
                run_xcode_tests.coalition_members(77, time.monotonic() - 1)
        inspect.assert_not_called()

    def test_launchd_cleanup_fails_closed_without_darwin_coalitions(self) -> None:
        with mock.patch.object(run_xcode_tests, "LIBPROC", None):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "Darwin coalition inspection is unavailable",
            ):
                run_xcode_tests.resource_coalition_id(os.getpid())

    def test_identity_bound_signal_has_no_pid_reuse_kill_gap(self) -> None:
        token = (0, 0, 0, 0, 0, 2222, 0, 41)
        original = run_xcode_tests.ProcessIdentity(2222, (10, 20), token)
        with mock.patch.object(
            run_xcode_tests, "signal_audit_token", return_value=False
        ) as atomic_send, mock.patch.object(
            run_xcode_tests, "process_identity"
        ) as inspect, mock.patch.object(run_xcode_tests, "signal_pid") as raw_send:
            self.assertFalse(run_xcode_tests.signal_identity(original, signal.SIGTERM))
        atomic_send.assert_called_once_with(token, signal.SIGTERM)
        inspect.assert_not_called()
        raw_send.assert_not_called()

    def test_coalition_signal_does_not_target_reused_pid(self) -> None:
        original = run_xcode_tests.ProcessIdentity(2222, (10, 20), (0, 0, 0, 0, 0, 2222, 0, 41))
        replacement = run_xcode_tests.ProcessIdentity(2222, (10, 21), (0, 0, 0, 0, 0, 2222, 0, 42))
        with mock.patch.object(
            run_xcode_tests, "coalition_members", return_value=[original]
        ), mock.patch.object(
            run_xcode_tests, "audit_token_signal_error", return_value=0
        ) as atomic_send, mock.patch.object(
            run_xcode_tests, "coalition_member_identity", return_value=replacement
        ), mock.patch.object(run_xcode_tests, "signal_pid") as raw_send:
            run_xcode_tests.signal_coalition_members(77, signal.SIGTERM, time.monotonic() + 1)
        atomic_send.assert_not_called()
        raw_send.assert_not_called()

    def test_coalition_signal_rechecks_identity_after_failed_atomic_signal(self) -> None:
        identity = coalition_identity(2222, 41)
        for after_refusal, failure in (
            (identity, refusal_detail(2222, signal.SIGTERM)),
            (None, None),
        ):
            with self.subTest(exited=after_refusal is None), mock.patch.object(
                run_xcode_tests, "coalition_members", return_value=[identity]
            ), mock.patch.object(
                run_xcode_tests,
                "coalition_member_identity",
                side_effect=[identity, after_refusal],
            ) as inspect, mock.patch.object(
                run_xcode_tests, "audit_token_signal_error", return_value=errno.EPERM
            ), mock.patch.object(
                run_xcode_tests, "LIBPROC", RefusingLibproc({2222: errno.EPERM})
            ):
                if failure is None:
                    run_xcode_tests.signal_coalition_members(
                        77, signal.SIGTERM, time.monotonic() + 1
                    )
                else:
                    with self.assertRaises(
                        run_xcode_tests.SimulatorLifecycleError
                    ) as raised:
                        run_xcode_tests.signal_coalition_members(
                            77, signal.SIGTERM, time.monotonic() + 1
                        )
                    self.assertEqual(
                        str(raised.exception),
                        "identity-bound coalition signal failed: "
                        f"{signaller_text()}: {failure}",
                    )
            self.assertEqual(inspect.call_count, 2)

    def test_coalition_signal_reaches_xcodebuild_after_newer_member_refuses(
        self,
    ) -> None:
        # Hosted run 40834751768: a newer member refused with EPERM, the
        # first refusal aborted each phase, and xcodebuild was never signalled.
        for requested in (signal.SIGINFO, signal.SIGINT, signal.SIGTERM):
            with self.subTest(requested=requested.name):
                libproc = RefusingLibproc({3333: errno.EPERM})
                with refusing_coalition(libproc), self.assertRaises(
                    run_xcode_tests.SimulatorLifecycleError
                ) as raised:
                    run_xcode_tests.signal_coalition_members(
                        77, requested, time.monotonic() + 2
                    )
                self.assertEqual(libproc.delivered, [(2222, requested)])
                self.assertEqual(
                    str(raised.exception),
                    "identity-bound coalition signal failed: "
                    f"{signaller_text()}: {refusal_detail(3333, requested)}",
                )

    def expire_member_lookup_on_call(
        self, call_number: int
    ) -> Callable[..., run_xcode_tests.ProcessIdentity | None]:
        lookup = run_xcode_tests.coalition_member_identity
        calls = 0

        def expiring_lookup(
            pid: int, coalition_id: int, deadline: float | None = None
        ) -> run_xcode_tests.ProcessIdentity | None:
            nonlocal calls
            calls += 1
            if calls == call_number:
                raise run_xcode_tests.OperationDeadlineExpired(
                    "Darwin coalition member lookup deadline expired"
                )
            return lookup(pid, coalition_id, deadline)

        return expiring_lookup

    def test_expired_coalition_signal_still_names_earlier_refusal(self) -> None:
        libproc = RefusingLibproc({3333: errno.EPERM})
        with refusing_coalition(libproc), mock.patch.object(
            run_xcode_tests,
            "coalition_member_identity",
            self.expire_member_lookup_on_call(3),
        ), self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
            run_xcode_tests.signal_coalition_members(
                77, signal.SIGTERM, time.monotonic() + 2
            )
        self.assertEqual(libproc.delivered, [])
        self.assertEqual(
            str(raised.exception),
            "Darwin coalition member lookup deadline expired; "
            f"{signaller_text()}: {refusal_detail(3333, signal.SIGTERM)}",
        )

    def test_expired_drain_round_keeps_previous_round_refusals(self) -> None:
        # Round one checks 3333 twice and kills 2222; round two expires on
        # its first lookup, before 3333 can refuse again.
        libproc = RefusingLibproc({3333: errno.EPERM})
        with refusing_coalition(libproc), mock.patch.object(
            run_xcode_tests,
            "coalition_member_identity",
            self.expire_member_lookup_on_call(4),
        ), self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
            run_xcode_tests.drain_coalition(77, time.monotonic() + 2)
        self.assertEqual(libproc.delivered, [(2222, signal.SIGKILL)])
        self.assertEqual(
            str(raised.exception),
            "Darwin coalition member lookup deadline expired; "
            f"{signaller_text()}: {refusal_detail(3333, signal.SIGKILL)}",
        )

    def test_coalition_refusal_text_caps_member_details(self) -> None:
        refusals = [f"member {index}" for index in range(6)]
        self.assertEqual(
            run_xcode_tests.coalition_refusal_text(refusals),
            f"{signaller_text()}: member 0, member 1, member 2, member 3, 2 more",
        )

    def test_coalition_drain_kills_xcodebuild_past_refusing_member(self) -> None:
        libproc = RefusingLibproc({3333: errno.EPERM})
        with refusing_coalition(libproc), self.assertRaises(
            run_xcode_tests.SimulatorLifecycleError
        ) as raised:
            run_xcode_tests.drain_coalition(77, time.monotonic() + 0.2)
        self.assertEqual(libproc.delivered, [(2222, signal.SIGKILL)])
        self.assertRegex(
            str(raised.exception),
            r"^(coalition cleanup incomplete|Darwin coalition "
            r"(census|member lookup) deadline expired); "
            + re.escape(
                f"{signaller_text()}: {refusal_detail(3333, signal.SIGKILL)}"
            )
            + "$",
        )

    def test_coalition_drain_reports_only_members_that_still_refuse(self) -> None:
        libproc = RefusingLibproc({3333: errno.EPERM, 2222: errno.EPERM})
        rounds = 0
        with refusing_coalition(libproc):
            census = run_xcode_tests.coalition_members

            def grant_xcodebuild_in_second_round(
                coalition_id: int, deadline: float | None = None
            ) -> list[run_xcode_tests.ProcessIdentity]:
                nonlocal rounds
                rounds += 1
                if rounds == 2:
                    del libproc.refusals[2222]
                return census(coalition_id, deadline)

            with mock.patch.object(
                run_xcode_tests, "coalition_members", grant_xcodebuild_in_second_round
            ), self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
                run_xcode_tests.drain_coalition(77, time.monotonic() + 0.2)
        self.assertGreater(rounds, 2)
        self.assertEqual(libproc.delivered, [(2222, signal.SIGKILL)])
        self.assertTrue(
            str(raised.exception).endswith(
                f"; {signaller_text()}: {refusal_detail(3333, signal.SIGKILL)}"
            ),
            str(raised.exception),
        )

    def test_cleanup_uses_retained_coalition_after_sidecar_corruption(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            job.coalition_path.write_text("{corrupt", encoding="utf-8")
            with mock.patch.object(
                run_xcode_tests, "resource_coalition_id", return_value=999
            ), mock.patch.object(
                run_xcode_tests, "signal_coalition_members"
            ) as send, mock.patch.object(
                run_xcode_tests, "bootout_job"
            ) as bootout, mock.patch.object(
                run_xcode_tests, "drain_coalition"
            ) as drain, mock.patch.object(
                run_xcode_tests, "confirm_job_absent"
            ) as absent:
                run_xcode_tests.cleanup_contained_job(job, None, False)
        self.assertTrue(send.call_args_list)
        self.assertTrue(all(call.args[0] == 77 for call in send.call_args_list))
        bootout.assert_called_once()
        drain.assert_called_once_with(77, mock.ANY)
        absent.assert_called_once()

    def wrapper_ack_result(
        self, acknowledgement: object | None
    ) -> tuple[int, mock.Mock, object]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            acknowledgement_path = root / "acknowledgement.json"
            if isinstance(acknowledgement, str):
                acknowledgement_path.write_text(acknowledgement, encoding="utf-8")
            elif acknowledgement is not None:
                run_xcode_tests.write_atomic_json(acknowledgement_path, acknowledgement)
            wrapper = run_xcode_tests.ProcessIdentity(2222, (10, 20), None)
            with mock.patch.object(
                run_xcode_tests, "CONTAINMENT_HANDSHAKE_SECONDS", 0.005
            ), mock.patch.object(
                run_xcode_tests, "process_identity", return_value=wrapper
            ), mock.patch.object(
                run_xcode_tests, "resource_coalition_id", return_value=77
            ), mock.patch.object(run_xcode_tests.subprocess, "Popen") as launch:
                result = run_xcode_tests.contained_child(
                    root / "status.json",
                    root / "identity.json",
                    root / "coalition.json",
                    acknowledgement_path,
                    "expected-token",
                    False,
                    ["target"],
                )
            status = run_xcode_tests.read_json(root / "status.json")
        return result, launch, status

    def test_missing_acknowledgement_never_starts_target(self) -> None:
        result, launch, status = self.wrapper_ack_result(None)
        self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
        launch.assert_not_called()
        self.assertIn("acknowledgement unavailable", str(status))

    def test_corrupt_acknowledgement_never_starts_target(self) -> None:
        result, launch, status = self.wrapper_ack_result("{corrupt")
        self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
        launch.assert_not_called()
        self.assertIn("invalid containment acknowledgement", str(status))

    def test_forged_acknowledgement_never_starts_target(self) -> None:
        acknowledgement = {"token": "forged", "resource_coalition_id": 77}
        result, launch, status = self.wrapper_ack_result(acknowledgement)
        self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
        launch.assert_not_called()
        self.assertIn("forged containment acknowledgement", str(status))

    def test_sandbox_failure_never_starts_target(self) -> None:
        acknowledgement = {"token": "expected-token", "resource_coalition_id": 77}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            run_xcode_tests.write_atomic_json(root / "acknowledgement.json", acknowledgement)
            wrapper = run_xcode_tests.ProcessIdentity(2222, (10, 20), None)
            with mock.patch.object(
                run_xcode_tests, "process_identity", return_value=wrapper
            ), mock.patch.object(
                run_xcode_tests, "resource_coalition_id", return_value=77
            ), mock.patch.object(
                run_xcode_tests,
                "deny_launchd_job_creation",
                side_effect=run_xcode_tests.SimulatorLifecycleError("sandbox rejected"),
            ), mock.patch.object(run_xcode_tests.subprocess, "Popen") as launch:
                result = run_xcode_tests.contained_child(
                    root / "status.json",
                    root / "identity.json",
                    root / "coalition.json",
                    root / "acknowledgement.json",
                    "expected-token",
                    False,
                    ["target"],
                )
            status = run_xcode_tests.read_json(root / "status.json")
        self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
        launch.assert_not_called()
        self.assertIn("sandbox rejected", str(status))

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin launchd")
    def test_target_cannot_submit_launchd_escape_or_touch_concurrent_job(self) -> None:
        escaped = f"com.pomodorough.ap6.escape.{uuid.uuid4().hex}"
        concurrent = f"com.pomodorough.ap6.concurrent.{uuid.uuid4().hex}"
        source = (
            "import subprocess,sys; "
            "result=subprocess.run(['/bin/launchctl','submit','-l',sys.argv[1],"
            "'--','/bin/sleep','60'],capture_output=True,text=True); "
            "print(f'SUBMIT_RC={result.returncode}',flush=True)"
        )
        concurrent_identity = None
        try:
            started = subprocess.run(
                ["/bin/launchctl", "submit", "-l", concurrent, "--", "/bin/sleep", "60"],
                capture_output=True,
                check=False,
                text=True,
            )
            self.assertEqual(started.returncode, 0, started.stderr)
            concurrent_identity = wait_for_launchd_service_identity(concurrent, "/bin/sleep")
            output = self.completed_contained_output(
                [sys.executable, "-c", source, escaped]
            )
            self.assertIn("SUBMIT_RC=1", output)
            self.assertIsNone(launchd_service_pid(escaped))
            self.assertEqual(
                run_xcode_tests.process_identity(concurrent_identity.pid),
                concurrent_identity,
            )
        finally:
            remove_test_launchd_service(escaped, None)
            remove_test_launchd_service(concurrent, concurrent_identity)

    def retaining_test(
        self, jobs: list[run_xcode_tests.LaunchdJob]
    ) -> unittest.TestCase:
        # A test in this class whose runner keeps each job, as a starved
        # label bootout makes it do.
        class RetainingTests(XcodeTestRunnerTests):
            def test_retain(inner) -> None:
                starved = run_xcode_tests.SimulatorLifecycleError("label bootout starved")
                with mock.patch.object(
                    run_xcode_tests, "bootout_job_label", side_effect=starved
                ), mock.patch.object(run_xcode_tests.sys, "stderr", io.StringIO()):
                    for job in jobs:
                        errors = ["containment abort failed"]
                        run_xcode_tests.retire_job_root(errors, job, None, "root removal failed")
                        inner.assertIn(f"launchd job retained: label={job.label} ", errors[-1])
                        inner.assertTrue(job.root.is_dir())

        return RetainingTests("test_retain")

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin launchd")
    def test_cleanup_boots_out_only_jobs_the_runner_retained(self) -> None:
        # R54-APB06 (APB04 I7): a direct-launchd test that fails under load
        # used to leave the job its runner kept loaded on the host.
        live, unloaded, concurrent = (run_xcode_tests.create_launchd_job() for _ in range(3))
        identities: dict[str, run_xcode_tests.ProcessIdentity] = {}
        try:
            for job in (live, concurrent):
                identities[job.label] = submit_sleeping_service(self, job.label)
            with tempfile.TemporaryDirectory() as directory:
                fixture = launchd_job(Path(directory))
                outcome = unittest.TestResult()
                self.retaining_test([live, unloaded, fixture]).run(outcome)
                self.assertEqual((outcome.testsRun, outcome.errors, outcome.failures), (1, [], []))
                self.assertTrue(fixture.root.is_dir())
            self.assertTrue(launchd_service_is_absent(live.label))
            self.assertTrue(wait_for_identity_exit(identities[live.label], 5))
            self.assertEqual(
                [job.root.exists() for job in (live, unloaded, concurrent)],
                [False, False, True],
            )
            self.assertEqual(
                run_xcode_tests.process_identity(identities[concurrent.label].pid),
                identities[concurrent.label],
            )
        finally:
            for job in (live, unloaded, concurrent):
                remove_test_launchd_service(job.label, identities.get(job.label))
                shutil.rmtree(job.root, ignore_errors=True)

    def test_cleanup_reports_and_keeps_a_job_it_cannot_boot_out(self) -> None:
        job = launchd_job(Path(tempfile.mkdtemp(prefix="pomodorough-xcode-tests-")))
        try:
            with mock.patch(
                f"{__name__}.boot_out_runner_label",
                return_value=f"{job.label}: bootout timed out",
            ), self.assertRaisesRegex(
                AssertionError,
                re.escape(f"retained launchd job left loaded: {job.label}: bootout timed out"),
            ):
                boot_out_retained_jobs([job])
            self.assertTrue(job.root.is_dir())
        finally:
            shutil.rmtree(job.root, ignore_errors=True)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin sandbox")
    def test_target_can_apply_package_manifest_sandbox(self) -> None:
        source = (
            "import subprocess,sys; "
            "result=subprocess.run(['/usr/bin/sandbox-exec','-p',sys.argv[1],"
            "'/usr/bin/true'],capture_output=True,text=True); "
            "print(f'NESTED_RC={result.returncode}',flush=True); "
            "print(result.stderr,flush=True)"
        )
        output = self.completed_contained_output(
            [sys.executable, "-c", source, PACKAGE_MANIFEST_SANDBOX]
        )
        self.assertIn("NESTED_RC=0\n", output)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin launchd")
    def test_nested_sandbox_cannot_submit_launchd_escape(self) -> None:
        source = (
            "import subprocess,sys; "
            "result=subprocess.run(['/usr/bin/sandbox-exec','-p',sys.argv[2],"
            "'/bin/launchctl','submit','-l',sys.argv[1],'--','/bin/sleep','60'],"
            "capture_output=True,text=True); "
            "print(f'SUBMIT_RC={result.returncode}',flush=True); "
            "print(result.stderr,flush=True)"
        )
        for profile in (PACKAGE_MANIFEST_SANDBOX, "(version 1)(allow default)"):
            escaped = f"com.pomodorough.apb02.escape.{uuid.uuid4().hex}"
            with self.subTest(profile=profile):
                try:
                    output = self.completed_contained_output(
                        [sys.executable, "-c", source, escaped, profile]
                    )
                    self.assertIn("SUBMIT_RC=1\n", output)
                    self.assertIsNone(launchd_service_pid(escaped))
                finally:
                    remove_test_launchd_service(escaped, None)

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin launchd")
    def test_other_system_tools_stay_inside_launchd_guard(self) -> None:
        escaped = f"com.pomodorough.apb02.escape.{uuid.uuid4().hex}"
        source = (
            "import subprocess,sys; "
            "result=subprocess.run(['/usr/bin/env','/bin/launchctl','submit','-l',"
            "sys.argv[1],'--','/bin/sleep','60'],capture_output=True,text=True); "
            "print(f'SUBMIT_RC={result.returncode}',flush=True)"
        )
        try:
            output = self.completed_contained_output([sys.executable, "-c", source, escaped])
            self.assertIn("SUBMIT_RC=1\n", output)
            self.assertIsNone(launchd_service_pid(escaped))
        finally:
            remove_test_launchd_service(escaped, None)

    def test_missing_coalition_sidecar_fails_before_acknowledgement(self) -> None:
        wrapper = run_xcode_tests.ProcessIdentity(2222, (10, 20), None)
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "contained coalition identity unavailable",
            ):
                run_xcode_tests.wait_for_containment_sidecar(
                    job, time.monotonic() + 0.005
                )
        self.assertFalse(job.acknowledgement_path.exists())

    def test_corrupt_coalition_sidecar_fails_before_acknowledgement(self) -> None:
        wrapper = run_xcode_tests.ProcessIdentity(2222, (10, 20), None)
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            job.coalition_path.write_text("{corrupt", encoding="utf-8")
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "invalid containment sidecar coalition.json",
            ):
                run_xcode_tests.wait_for_containment_sidecar(
                    job, time.monotonic() + 1
                )
        self.assertFalse(job.acknowledgement_path.exists())

    def test_forged_coalition_sidecar_fails_before_acknowledgement(self) -> None:
        wrapper = run_xcode_tests.ProcessIdentity(2222, (10, 20), None)
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            run_xcode_tests.write_atomic_json(
                job.coalition_path,
                {
                    "resource_coalition_id": 88,
                    "wrapper": run_xcode_tests.identity_payload(wrapper),
                },
            )
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "forged contained coalition identity",
            ):
                payload = run_xcode_tests.read_json(job.coalition_path)
                run_xcode_tests.validate_containment_sidecar(job, wrapper, payload)
        self.assertFalse(job.acknowledgement_path.exists())

    def test_acknowledgement_fsync_timeout_fails_closed_without_overlap(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            marker = root / "fsync-entered"
            delayed_fsync = textwrap.dedent(
                """
                import os
                import time
                def delayed_fsync(_descriptor):
                    open(os.environ["POMODOROUGH_FSYNC_MARKER"], "w").close()
                    time.sleep(30)
                os.fsync = delayed_fsync
                """
            )
            job = launchd_job(root)
            deadline = time.monotonic() + 1.0
            original_popen = subprocess.Popen
            writers: list[subprocess.Popen[bytes]] = []

            def capture_writer(*arguments: object, **options: object) -> object:
                writer = original_popen(*arguments, **options)
                writers.append(writer)
                return writer

            with mock.patch.dict(
                os.environ, {"POMODOROUGH_FSYNC_MARKER": str(marker)}
            ), mock.patch.object(
                run_xcode_tests,
                "ATOMIC_WRITER_PROGRAM",
                delayed_fsync + run_xcode_tests.ATOMIC_WRITER_PROGRAM,
            ), mock.patch.object(
                run_xcode_tests.subprocess, "Popen", side_effect=capture_writer
            ), self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "write deadline expired"
            ):
                run_xcode_tests.write_containment_acknowledgement(
                    job, "token", 77, deadline
                )
            finished = time.monotonic()
            self.assertTrue(marker.exists())
            self.assertFalse(job.acknowledgement_path.exists())
            self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])
        self.assertEqual(len(writers), 1)
        self.assertIsNotNone(writers[0].poll())
        self.assertLess(finished, deadline + 0.25)

    def test_atomic_root_publication_interrupt_closes_real_descriptor(self) -> None:
        captured: list[int] = []
        real_open = run_xcode_tests.acquire_open_descriptor
        open_descriptor = recorded_descriptor_acquisition(real_open, captured)

        primary = DirectSpawnCleanupSignal("atomic root publication interrupted")
        offset = unique_opcode_offset(
            run_xcode_tests.open_atomic_directory, "STORE_FAST", "root"
        )
        with mock.patch.object(
            run_xcode_tests, "acquire_open_descriptor", side_effect=open_descriptor
        ):
            interrupt_with_base_exception_at_opcode(
                run_xcode_tests.open_atomic_directory,
                offset,
                lambda: run_xcode_tests.open_atomic_directory(Path("/")),
                primary,
            )
        self.assertEqual(len(captured), 1)
        with self.assertRaises(OSError):
            os.fstat(captured[0])

    def test_atomic_component_publication_interrupt_closes_real_descriptors(self) -> None:
        captured: list[int] = []
        real_open = run_xcode_tests.acquire_open_descriptor
        open_descriptor = recorded_descriptor_acquisition(real_open, captured)

        offsets = [
            instruction.offset
            for instruction in dis.get_instructions(
                run_xcode_tests.open_atomic_directory
            )
            if instruction.opname == "POP_TOP"
        ]
        primary = DirectSpawnCleanupSignal("atomic component publication interrupted")
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
            run_xcode_tests, "acquire_open_descriptor", side_effect=open_descriptor
        ):
            path = run_xcode_tests.canonical_atomic_path(Path(directory))
            interrupt_with_base_exception_at_opcode(
                run_xcode_tests.open_atomic_directory,
                offsets[0],
                lambda: run_xcode_tests.open_atomic_directory(path),
                primary,
            )
        self.assertGreaterEqual(len(captured), 2)
        for descriptor in captured:
            with self.assertRaises(OSError):
                os.fstat(descriptor)

    def test_atomic_temporary_publication_interrupt_closes_real_descriptors(self) -> None:
        captured: list[int] = []
        real_open = run_xcode_tests.acquire_open_descriptor
        open_descriptor = recorded_descriptor_acquisition(real_open, captured)

        primary = DirectSpawnCleanupSignal("atomic temporary publication interrupted")
        offset = unique_opcode_offset(
            run_xcode_tests.open_atomic_write, "STORE_FAST", "descriptor"
        )
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            temporary = explicit_atomic_temporary(target)
            with mock.patch.object(
                run_xcode_tests, "acquire_open_descriptor", side_effect=open_descriptor
            ):
                interrupt_with_base_exception_at_opcode(
                    run_xcode_tests.open_atomic_write,
                    offset,
                    lambda: run_xcode_tests.open_atomic_write(target, temporary),
                    primary,
                )
        self.assertGreaterEqual(len(captured), 2)
        for descriptor in captured:
            with self.assertRaises(OSError):
                os.fstat(descriptor)

    def test_atomic_duplicate_publication_interrupt_closes_real_fd(self) -> None:
        descriptor, peer = os.pipe()
        duplicates: list[int] = []
        real_dup = run_xcode_tests.acquire_duplicate_descriptor
        duplicate = recorded_descriptor_acquisition(real_dup, duplicates)

        primary = DirectSpawnCleanupSignal("atomic duplicate publication interrupted")
        offset = unique_opcode_offset(
            run_xcode_tests.open_atomic_stream, "STORE_DEREF", "duplicate"
        )
        try:
            with mock.patch.object(
                run_xcode_tests, "acquire_duplicate_descriptor", side_effect=duplicate
            ):
                interrupt_with_base_exception_at_opcode(
                    run_xcode_tests.open_atomic_stream,
                    offset,
                    lambda: run_xcode_tests.open_atomic_stream(descriptor),
                    primary,
                )
            primary.__traceback__ = None
            gc.collect()
            os.fstat(descriptor)
            with self.assertRaises(OSError):
                os.fstat(duplicates[0])
        finally:
            os.close(descriptor)
            os.close(peer)

    def test_atomic_fdopen_failure_closes_real_duplicate(self) -> None:
        descriptor, peer = os.pipe()
        duplicates: list[int] = []
        real_dup = run_xcode_tests.acquire_duplicate_descriptor
        primary = DirectSpawnCleanupSignal("atomic fdopen interrupted")
        duplicate = recorded_descriptor_acquisition(real_dup, duplicates)

        try:
            with mock.patch.object(
                run_xcode_tests, "acquire_duplicate_descriptor", side_effect=duplicate
            ), mock.patch.object(run_xcode_tests.os, "fdopen", side_effect=primary):
                with self.assertRaises(DirectSpawnCleanupSignal) as raised:
                    run_xcode_tests.open_atomic_stream(descriptor)
            self.assertIs(raised.exception, primary)
            os.fstat(descriptor)
            with self.assertRaises(OSError):
                os.fstat(duplicates[0])
        finally:
            os.close(descriptor)
            os.close(peer)

    def test_atomic_stream_failures_remove_temporary_file(self) -> None:
        for operation in ("write", "flush"):
            with self.subTest(
                operation=operation
            ), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                target = root / "acknowledgement.json"
                temporary = explicit_atomic_temporary(target)
                real_fdopen = os.fdopen

                def failing_fdopen(descriptor: int, mode: str) -> mock.MagicMock:
                    real_stream = real_fdopen(descriptor, mode)
                    stream = mock.MagicMock(wraps=real_stream)
                    getattr(stream, operation).side_effect = OSError(
                        f"forced {operation} failure"
                    )
                    return stream

                with mock.patch.object(
                    run_xcode_tests.os, "fdopen", side_effect=failing_fdopen
                ), self.assertRaisesRegex(OSError, f"forced {operation} failure"):
                    run_xcode_tests.write_atomic_bytes(
                        target, b"acknowledgement", temporary
                    )
                self.assertEqual(list(root.iterdir()), [])

    def test_direct_atomic_writer_fsync_failure_removes_temporary_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            temporary = explicit_atomic_temporary(target)
            with mock.patch.object(
                run_xcode_tests.os,
                "fsync",
                side_effect=OSError("forced fsync failure"),
            ):
                result, _ = invoke_atomic_writer(target, temporary)
            self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertFalse(temporary.exists())

    def test_direct_atomic_writer_rejects_unowned_temporary_paths(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            valid_name = explicit_atomic_temporary(target).name
            paths = (
                target,
                root / "other" / valid_name,
                target.with_suffix(".0123456789abcdeg.tmp"),
                root / "nested" / ".." / valid_name,
            )
            for temporary in paths:
                with self.subTest(temporary=temporary):
                    result, stderr = invoke_atomic_writer(target, temporary)
                    self.assertEqual(
                        result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
                    )
                    self.assertIn("invalid atomic temporary path", stderr)
                    self.assertEqual(target.read_bytes(), b"original")

    def test_direct_atomic_writer_rejects_symlink_equivalent_temporary(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            temporary = explicit_atomic_temporary(target)
            temporary.symlink_to(target)
            result, stderr = invoke_atomic_writer(target, temporary)
            self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
            self.assertIn("atomic temporary path already exists", stderr)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertTrue(temporary.is_symlink())

    def test_direct_atomic_writer_rejects_destination_symlink_to_temp(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            temporary = explicit_atomic_temporary(target)
            target.symlink_to(temporary)
            result, stderr = invoke_atomic_writer(target, temporary)
            self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
            self.assertIn("atomic destination is not a regular file", stderr)
            self.assertEqual(target.readlink(), temporary)
            self.assertFalse(temporary.exists())

    def test_real_atomic_writer_rejects_unrelated_destination_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            unrelated = root / "unrelated.json"
            unrelated.write_bytes(b"unrelated")
            target = root / "acknowledgement.json"
            target.symlink_to(unrelated)
            temporary = explicit_atomic_temporary(target)
            result = subprocess.run(
                [sys.executable, RUNNER, "--atomic-writer", target, temporary],
                input=b"replacement",
                capture_output=True,
                check=False,
            )
            self.assertEqual(result.returncode, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
            self.assertIn(b"atomic destination is not a regular file", result.stderr)
            self.assertEqual(target.readlink(), unrelated)
            self.assertEqual(unrelated.read_bytes(), b"unrelated")
            self.assertFalse(temporary.exists())

    def test_direct_atomic_writer_rejects_non_regular_destination(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.mkdir()
            temporary = explicit_atomic_temporary(target)
            result, stderr = invoke_atomic_writer(target, temporary)
            self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
            self.assertIn("atomic destination is not a regular file", stderr)
            self.assertTrue(target.is_dir())
            self.assertFalse(temporary.exists())

    def test_direct_atomic_writer_only_prepares_valid_temporary(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            temporary = explicit_atomic_temporary(target)
            result, stderr = invoke_atomic_writer(target, temporary)
            self.assertEqual(result, 0)
            self.assertEqual(stderr, "")
            self.assertEqual(target.read_bytes(), b"original")
            self.assertFalse(temporary.exists())

    def test_real_direct_atomic_writer_prepares_without_committing(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            temporary = explicit_atomic_temporary(target)
            result = subprocess.run(
                [sys.executable, RUNNER, "--atomic-writer", target, temporary],
                input=b"replacement",
                capture_output=True,
                check=False,
            )
            self.assertEqual(result.returncode, 0, result.stderr.decode())
            self.assertEqual(target.read_bytes(), b"original")
            self.assertFalse(temporary.exists())

    def test_atomic_commit_replaces_absent_and_existing_destination(self) -> None:
        for original in (None, b"original"):
            with self.subTest(original=original), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                target = root / "acknowledgement.json"
                if original is not None:
                    target.write_bytes(original)
                run_xcode_tests.write_atomic_bytes(target, b"replacement")
                self.assertEqual(target.read_bytes(), b"replacement")
                self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])

    def test_atomic_commit_rejects_requested_directory_replacement(self) -> None:
        for phase in ("before", "during", "after"):
            for replacement in ("directory", "symlink"):
                for original in (None, b"original"):
                    with self.subTest(
                        phase=phase, replacement=replacement, original=original
                    ):
                        assert_atomic_directory_race(
                            self, phase, replacement, original
                        )

    def test_atomic_directory_fsync_failure_restores_destination(self) -> None:
        original_fsync = os.fsync

        def fail_directory_sync(descriptor: int) -> None:
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                raise OSError("forced directory fsync failure")
            original_fsync(descriptor)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            with mock.patch.object(
                run_xcode_tests.os, "fsync", side_effect=fail_directory_sync
            ), self.assertRaisesRegex(OSError, "forced directory fsync failure"):
                run_xcode_tests.write_atomic_bytes(target, b"replacement")
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])

    def test_atomic_commit_rejects_final_entry_substitutions(self) -> None:
        replacements = ("symlink", "regular", "hardlink", "rename")
        for raced_entry in ("temporary", "destination"):
            for had_destination in (False, True):
                for replacement in replacements:
                    with self.subTest(
                        entry=raced_entry,
                        existing=had_destination,
                        replacement=replacement,
                    ), tempfile.TemporaryDirectory() as directory:
                        root = Path(directory)
                        target = root / "acknowledgement.json"
                        if had_destination:
                            target.write_bytes(b"original")
                        temporary = explicit_atomic_temporary(target)
                        attacker = root / "attacker.json"
                        attacker.write_bytes(b"attacker")
                        raced_path = temporary if raced_entry == "temporary" else target
                        rename = atomic_race_rename(raced_path, attacker, replacement)
                        with mock.patch.object(
                            run_xcode_tests, "rename_atomic_entries", side_effect=rename
                        ), self.assertRaises(OSError):
                            run_xcode_tests.write_atomic_bytes(
                                target, b"replacement", temporary
                            )
                        assert_atomic_race_outcome(
                            self, target, temporary, attacker,
                            raced_entry, replacement, had_destination,
                        )

    def test_atomic_rollback_rejects_displaced_entry_replacement(self) -> None:
        for replacement in ("symlink", "regular", "hardlink", "rename"):
            with self.subTest(replacement=replacement):
                assert_displaced_temp_replacement_rejected(self, replacement)

    def test_atomic_rollback_rejects_last_boundary_substitutions(self) -> None:
        for raced_entry in ("destination", "temporary"):
            with self.subTest(entry=raced_entry):
                assert_rollback_substitution_rejected(self, raced_entry)

    def test_atomic_namespace_mutations_are_synced_in_order(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            events: list[str] = []
            original_fsync = os.fsync
            original_rename = run_xcode_tests.rename_atomic_entries
            original_unlink = os.unlink

            def record_sync(descriptor: int) -> None:
                kind = "directory-sync" if stat.S_ISDIR(os.fstat(descriptor).st_mode) else "file-sync"
                events.append(kind)
                original_fsync(descriptor)

            def record_rename(*arguments: object) -> None:
                events.append("rename")
                original_rename(*arguments)  # type: ignore[arg-type]

            def record_unlink(*arguments: object, **options: object) -> None:
                events.append("unlink")
                original_unlink(*arguments, **options)  # type: ignore[arg-type]

            with mock.patch.object(
                run_xcode_tests.os, "fsync", side_effect=record_sync
            ), mock.patch.object(
                run_xcode_tests, "rename_atomic_entries", side_effect=record_rename
            ), mock.patch.object(
                run_xcode_tests.os, "unlink", side_effect=record_unlink
            ):
                run_xcode_tests.write_atomic_bytes(target, b"replacement")
            self.assertEqual(
                events,
                ["file-sync", "rename", "directory-sync", "unlink", "directory-sync"],
            )

    def test_atomic_rollback_namespace_mutations_are_synced_in_order(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            events: list[str] = []
            original_fsync = os.fsync
            original_rename = run_xcode_tests.rename_atomic_entries
            original_unlink = os.unlink
            directory_syncs = 0

            def record_sync(descriptor: int) -> None:
                nonlocal directory_syncs
                is_directory = stat.S_ISDIR(os.fstat(descriptor).st_mode)
                events.append("directory-sync" if is_directory else "file-sync")
                if is_directory:
                    directory_syncs += 1
                    if directory_syncs == 1:
                        raise OSError("forced commit sync failure")
                original_fsync(descriptor)

            def record_rename(*arguments: object) -> None:
                events.append("rename")
                original_rename(*arguments)  # type: ignore[arg-type]

            def record_unlink(*arguments: object, **options: object) -> None:
                events.append("unlink")
                original_unlink(*arguments, **options)  # type: ignore[arg-type]

            with mock.patch.object(
                run_xcode_tests.os, "fsync", side_effect=record_sync
            ), mock.patch.object(
                run_xcode_tests, "rename_atomic_entries", side_effect=record_rename
            ), mock.patch.object(
                run_xcode_tests.os, "unlink", side_effect=record_unlink
            ), self.assertRaisesRegex(OSError, "forced commit sync failure"):
                run_xcode_tests.write_atomic_bytes(target, b"replacement")
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(
                events,
                [
                    "file-sync", "rename", "directory-sync", "rename",
                    "directory-sync", "unlink", "directory-sync",
                ],
            )

    def test_atomic_cleanup_sync_failure_rejects_committed_success(self) -> None:
        original_fsync = os.fsync
        directory_syncs = 0

        def fail_cleanup_sync(descriptor: int) -> None:
            nonlocal directory_syncs
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                directory_syncs += 1
                if directory_syncs == 2:
                    raise OSError("forced cleanup sync failure")
            original_fsync(descriptor)

        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            with mock.patch.object(
                run_xcode_tests.os, "fsync", side_effect=fail_cleanup_sync
            ), self.assertRaisesRegex(OSError, "forced cleanup sync failure"):
                run_xcode_tests.write_atomic_bytes(target, b"replacement")
            self.assertEqual(target.read_bytes(), b"replacement")
            self.assertEqual(list(Path(directory).glob("*.tmp")), [])

    def test_atomic_cleanup_sync_failure_preserves_commit_error(self) -> None:
        original_fsync = os.fsync
        primary = OSError("forced commit sync failure")
        directory_syncs = 0

        def fail_namespace_syncs(descriptor: int) -> None:
            nonlocal directory_syncs
            if stat.S_ISDIR(os.fstat(descriptor).st_mode):
                directory_syncs += 1
                if directory_syncs == 1:
                    raise primary
                if directory_syncs == 3:
                    raise OSError("forced cleanup sync failure")
            original_fsync(descriptor)

        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            with mock.patch.object(
                run_xcode_tests.os, "fsync", side_effect=fail_namespace_syncs
            ), self.assertRaises(OSError) as raised:
                run_xcode_tests.write_atomic_bytes(target, b"replacement")
            self.assertIs(raised.exception, primary)
            self.assertEqual(str(primary), "forced commit sync failure")
            self.assertIn(
                "forced cleanup sync failure", exception_evidence(primary)
            )
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(list(Path(directory).glob("*.tmp")), [])

    def test_atomic_writer_rejects_intermediate_symlink_alias(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            actual = root / "actual"
            actual.mkdir()
            alias = root / "alias"
            alias.symlink_to(actual, target_is_directory=True)
            target = alias / "acknowledgement.json"
            temporary = explicit_atomic_temporary(target)
            result = subprocess.run(
                [sys.executable, RUNNER, "--atomic-writer", target, temporary],
                input=b"replacement",
                capture_output=True,
                check=False,
            )
            self.assertEqual(
                result.returncode, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
            )
            self.assertRegex(
                result.stderr, rb"(Not a directory|Too many levels of symbolic links)"
            )
            self.assertEqual(list(actual.iterdir()), [])

    def test_atomic_replace_failure_removes_temporary_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            with mock.patch.object(
                run_xcode_tests,
                "rename_atomic_entries",
                side_effect=OSError("forced replace failure"),
            ), self.assertRaisesRegex(OSError, "forced replace failure"):
                run_xcode_tests.write_atomic_bytes(target, b"acknowledgement")
            self.assertEqual(list(root.iterdir()), [])

    def test_atomic_cleanup_failure_does_not_mask_primary_error(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            primary = OSError("primary fsync failure")
            cleanup = OSError("cleanup unlink failure")
            with mock.patch.object(
                run_xcode_tests.os,
                "fsync",
                side_effect=primary,
            ), mock.patch.object(
                run_xcode_tests.os,
                "unlink",
                side_effect=cleanup,
            ), self.assertRaises(OSError) as raised:
                run_xcode_tests.write_atomic_bytes(target, b"acknowledgement")
            self.assertIs(raised.exception, primary)
            self.assertEqual(str(primary), "primary fsync failure")
            self.assertIn(
                "atomic temporary cleanup failed: cleanup unlink failure",
                exception_evidence(primary),
            )
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(len(list(Path(directory).glob("*.tmp"))), 1)

    def test_atomic_cleanup_failure_surfaces_without_primary_error(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            temporary = explicit_atomic_temporary(target)
            cleanup = OSError("cleanup unlink failure")
            with mock.patch.object(
                run_xcode_tests, "commit_atomic_write"
            ), mock.patch.object(
                run_xcode_tests.os, "unlink", side_effect=cleanup
            ), self.assertRaisesRegex(OSError, "cleanup unlink failure") as raised:
                run_xcode_tests.write_atomic_bytes(
                    target, b"acknowledgement", temporary
                )
            self.assertIs(raised.exception, cleanup)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertTrue(temporary.exists())

    def test_bounded_atomic_timeout_preserves_primary_and_removes_temp(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "acknowledgement.json"
            target.write_bytes(b"original")
            temporary = explicit_atomic_temporary(target)
            process = mock.Mock(spec=subprocess.Popen)
            process.args = ["atomic-writer"]
            process.communicate.side_effect = subprocess.TimeoutExpired([], 1)
            process.stdin = mock.Mock()
            process.stderr = mock.Mock()
            cleanup = OSError("containment acknowledgement writer could not be terminated")
            with mock.patch.object(
                run_xcode_tests, "atomic_temporary_path", return_value=temporary
            ), mock.patch.object(
                run_xcode_tests.subprocess, "Popen", return_value=process
            ), mock.patch.object(
                run_xcode_tests, "terminate_bounded_writer", side_effect=cleanup
            ), self.assertRaises(OSError) as raised:
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"acknowledgement",
                    time.monotonic() + 1,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            self.assertEqual(
                str(raised.exception),
                "containment acknowledgement write deadline expired",
            )
            self.assertIn(
                "containment acknowledgement writer cleanup failed: containment "
                "acknowledgement writer could not be terminated",
                exception_evidence(raised.exception),
            )
            self.assertIsInstance(raised.exception.__cause__, subprocess.TimeoutExpired)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertFalse(temporary.exists())

    def test_writer_cleanup_tolerates_exit_after_poll_only(self) -> None:
        with self.subTest(race="writer exits after poll"):
            if sys.platform != "darwin":
                self.skipTest("requires Darwin process groups")
            # waitid(WNOWAIT) leaves the exited session leader unreaped, as a
            # writer that exits between poll() and killpg() does.
            writer = subprocess.Popen([sys.executable, "-c", "pass"], start_new_session=True)
            self.addCleanup(writer.wait)
            os.waitid(os.P_PID, writer.pid, os.WEXITED | os.WNOWAIT)
            with mock.patch.object(writer, "poll", return_value=None):
                run_xcode_tests.terminate_bounded_writer(
                    writer, time.monotonic() + 1, "timeout evidence"
                )
            self.assertEqual(writer.returncode, 0)
        with self.subTest(race="unexpected kill error"):
            writer = mock.Mock(spec=subprocess.Popen)
            writer.pid = 900
            writer.poll.return_value = None
            with mock.patch.object(
                run_xcode_tests.os,
                "killpg",
                side_effect=OSError(errno.EINVAL, "Invalid argument"),
            ), self.assertRaisesRegex(
                OSError, "timeout evidence writer kill failed: .*Invalid argument"
            ):
                run_xcode_tests.terminate_bounded_writer(
                    writer, time.monotonic() + 1, "timeout evidence"
                )

    def test_bounded_atomic_timeout_blocks_late_child_commit(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            temporary = explicit_atomic_temporary(target)
            release = threading.Event()
            finished = threading.Event()
            commit_errors: list[OSError] = []
            threads: list[threading.Thread] = []
            spawn = late_atomic_commit_popen(release, finished, commit_errors, threads)
            with mock.patch.object(
                run_xcode_tests, "atomic_temporary_path", return_value=temporary
            ), mock.patch.object(
                run_xcode_tests.subprocess, "Popen", side_effect=spawn
            ), mock.patch.object(
                run_xcode_tests.os, "killpg", side_effect=OSError("forced kill failure")
            ), self.assertRaises(OSError) as raised:
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"replacement",
                    time.monotonic() + 0.2,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            self.assertEqual(
                str(raised.exception),
                "containment acknowledgement write deadline expired",
            )
            message = exception_evidence(raised.exception)
            self.assertIn("forced kill failure", message)
            self.assertIn("could not be terminated", message)
            self.assertIn("forced stdin close failure", message)
            self.assertIn("forced stderr close failure", message)
            self.assertIsInstance(raised.exception.__cause__, subprocess.TimeoutExpired)
            release.set()
            self.assertTrue(finished.wait(1))
            threads[0].join(1)
            self.assertIsInstance(commit_errors[0], FileNotFoundError)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertFalse(temporary.exists())

    def test_bounded_atomic_rejects_temporary_substitution(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            attacker = root / "attacker.json"
            attacker.write_bytes(b"attacker")
            temporary = explicit_atomic_temporary(target)
            process = mock.Mock(spec=subprocess.Popen)
            process.returncode = 0

            def substitute(*_arguments: object) -> bytes:
                temporary.unlink()
                temporary.symlink_to(attacker)
                return b""

            with mock.patch.object(
                run_xcode_tests, "atomic_temporary_path", return_value=temporary
            ), mock.patch.object(
                run_xcode_tests.subprocess, "Popen", return_value=process
            ), mock.patch.object(
                run_xcode_tests, "communicate_bounded_writer", side_effect=substitute
            ), self.assertRaisesRegex(OSError, "untrusted atomic temporary file"):
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"replacement",
                    time.monotonic() + 1,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(attacker.read_bytes(), b"attacker")
            self.assertTrue(temporary.is_symlink())

    def test_bounded_atomic_parent_replace_failure_removes_temp(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            with mock.patch.object(
                run_xcode_tests,
                "rename_atomic_entries",
                side_effect=OSError("forced parent replace failure"),
            ), self.assertRaisesRegex(OSError, "forced parent replace failure"):
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"replacement",
                    time.monotonic() + 1,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])

    def test_bounded_atomic_directory_sync_completes_before_deadline(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            deadline = time.monotonic() + BOUNDED_ATOMIC_TEST_SECONDS
            with directory_sync_control(root, ("ok", "ok")):
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"replacement",
                    deadline,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            finished = time.monotonic()
            self.assertEqual(target.read_bytes(), b"replacement")
            self.assertEqual((root / "directory-sync-control").read_text(), "2")
            self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])
            assert_directory_sync_stages(self, root, ("ok", "ok"), deadline, finished)

    def test_bounded_atomic_commit_sync_hang_obeys_deadline(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            deadline = time.monotonic() + BOUNDED_ATOMIC_HANG_DEADLINE_SECONDS
            with directory_sync_control(root, ("hang",)), self.assertRaisesRegex(
                OSError, "directory synchronization write deadline expired"
            ):
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"replacement",
                    deadline,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            finished = time.monotonic()
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])
            assert_hung_sync_reaped(self, root)
            assert_directory_sync_stages(
                self, root, ("hang",), deadline, finished, BOUNDED_ATOMIC_HANG_DEADLINE_SECONDS
            )

    def test_bounded_atomic_cleanup_sync_hang_rejects_success(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            deadline = time.monotonic() + BOUNDED_ATOMIC_HANG_DEADLINE_SECONDS
            with directory_sync_control(root, ("ok", "hang")), self.assertRaisesRegex(
                OSError, "cleanup write deadline expired"
            ):
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"replacement",
                    deadline,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            finished = time.monotonic()
            self.assertEqual(target.read_bytes(), b"replacement")
            self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])
            assert_hung_sync_reaped(self, root)
            assert_directory_sync_stages(
                self, root, ("ok", "hang"), deadline, finished, BOUNDED_ATOMIC_HANG_DEADLINE_SECONDS
            )

    def test_bounded_atomic_rollback_sync_hang_preserves_primary(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            target = root / "acknowledgement.json"
            target.write_bytes(b"original")
            deadline = time.monotonic() + BOUNDED_ATOMIC_HANG_DEADLINE_SECONDS
            with directory_sync_control(root, ("error", "hang")), self.assertRaises(
                OSError
            ) as raised:
                run_xcode_tests.write_bytes_bounded(
                    target,
                    b"replacement",
                    deadline,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            finished = time.monotonic()
            self.assertIn("forced directory sync failure", str(raised.exception))
            evidence = exception_evidence(raised.exception)
            self.assertIn("rollback failed", evidence)
            self.assertIn("deadline expired", evidence)
            self.assertEqual(target.read_bytes(), b"original")
            self.assertEqual(list(root.glob("acknowledgement.*.tmp")), [])
            assert_hung_sync_reaped(self, root)
            assert_directory_sync_stages(
                self, root, ("error", "hang"), deadline, finished, BOUNDED_ATOMIC_HANG_DEADLINE_SECONDS
            )

    def test_job_root_signal_uses_persisted_audit_identity(self) -> None:
        token = (0, 0, 0, 0, 0, 2222, 0, 41)
        original = run_xcode_tests.ProcessIdentity(2222, (10, 20), token)
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            run_xcode_tests.write_atomic_json(
                job.identity_path, run_xcode_tests.identity_payload(original)
            )
            with mock.patch.object(
                run_xcode_tests, "signal_audit_token", return_value=True
            ) as send, mock.patch.object(run_xcode_tests, "process_identity") as inspect:
                self.assertTrue(run_xcode_tests.signal_job_root(job, signal.SIGTERM))
        send.assert_called_once_with(token, signal.SIGTERM)
        inspect.assert_not_called()

    def test_lifecycle_commands_share_one_absolute_deadline(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            args.wall_deadline = time.monotonic() + 0.8
            started = time.monotonic()
            with self.assertRaises(run_xcode_tests.SimulatorLifecycleError):
                run_xcode_tests.lifecycle_command(
                    args,
                    "consume-budget",
                    [sys.executable, "-c", "import time; time.sleep(30)"],
                    timeout=30,
                )
            with mock.patch.object(run_xcode_tests.subprocess, "Popen") as launch:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "wall timeout exhausted"
                ):
                    run_xcode_tests.lifecycle_command(
                        args, "after-budget", [sys.executable, "-c", "pass"]
                    )
            elapsed = time.monotonic() - started
        launch.assert_not_called()
        self.assertLess(elapsed, 1.0)

    def test_cleanup_deadline_caps_global_and_standalone_cleanup(self) -> None:
        with mock.patch.object(run_xcode_tests.time, "monotonic", return_value=10.0):
            standalone = run_xcode_tests.cleanup_deadline(None)
            distant = run_xcode_tests.cleanup_deadline(100.0)
            urgent = run_xcode_tests.cleanup_deadline(10.25)
        self.assertEqual(standalone, 10.0 + run_xcode_tests.CLEANUP_RESERVE_SECONDS)
        self.assertEqual(distant, 10.0 + run_xcode_tests.CLEANUP_RESERVE_SECONDS)
        self.assertEqual(urgent, 10.25)

    def test_launchd_domain_failure_does_not_create_job_root(self) -> None:
        failure = run_xcode_tests.SimulatorLifecycleError("domain unavailable")
        with mock.patch.object(
            run_xcode_tests, "launchd_domain", side_effect=failure
        ), mock.patch.object(run_xcode_tests.tempfile, "mkdtemp") as create_root:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "domain unavailable"
            ) as raised:
                run_xcode_tests.create_launchd_job()
        self.assertIs(raised.exception, failure)
        create_root.assert_not_called()

    def test_launchctl_returned_command_reaps_lingering_descendant(self) -> None:
        source = (
            "import subprocess,sys; "
            "child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'],"
            "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
            "print(child.pid,flush=True)"
        )
        with mock.patch.object(run_xcode_tests, "LAUNCHCTL", sys.executable):
            result = run_xcode_tests.launchctl_run(
                ["-c", source], launchctl_test_deadline(4), 2
            )
        child_pid = int(result.stdout.strip())
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_launchctl_reaps_reparented_late_descendant(self) -> None:
        grandchild = "import time;time.sleep(30)"
        intermediary = (
            "import subprocess,sys; "
            f"child=subprocess.Popen([sys.executable,'-c',{grandchild!r}],"
            "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
            "print(child.pid,flush=True)"
        )
        source = (
            "import subprocess,sys; "
            f"middle=subprocess.run([sys.executable,'-c',{intermediary!r}],"
            "capture_output=True,text=True,check=True); print(middle.stdout,flush=True)"
        )
        with mock.patch.object(run_xcode_tests, "LAUNCHCTL", sys.executable):
            result = run_xcode_tests.launchctl_run(
                ["-c", source], launchctl_test_deadline(4), 2
            )
        child_pid = int(result.stdout.strip())
        try:
            self.assertTrue(self.wait_until_process_exits(child_pid))
        finally:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_launchctl_total_deadline_includes_nested_cleanup(self) -> None:
        authenticate_by, command_seconds, cleanup_by = (
            run_xcode_tests.launchctl_deadlines(10.0, 26.0, 10.0, None)
        )
        self.assertEqual(authenticate_by, 17.0)
        self.assertEqual(command_seconds, 7.0)
        self.assertEqual(cleanup_by, 26.0)
        self.assertEqual(
            cleanup_by - authenticate_by - command_seconds,
            run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS,
        )

    def test_lifecycle_bootstrap_accepts_delays_through_ten_seconds(self) -> None:
        for delay in (2.01, 10.0):
            with self.subTest(delay=delay):
                result = simulated_launchctl_delay(delay)
                self.assertEqual(result.returncode, 0)

    def test_lifecycle_bootstrap_rejects_delay_over_ten_seconds(self) -> None:
        with self.assertRaisesRegex(
            run_xcode_tests.SimulatorLifecycleError, "launchctl timed out"
        ):
            simulated_launchctl_delay(10.01)

    def test_timeout_evidence_probe_cannot_enter_cleanup_reserve(self) -> None:
        clock = [18.0]
        wall_deadline = (
            clock[0] + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS + 0.25
        )
        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(run_xcode_tests, "launchctl_result") as launch:
            evidence_deadline = run_xcode_tests.process_evidence_deadline(
                wall_deadline
            )
            evidence = run_xcode_tests.launchd_job_evidence(
                launchd_job(Path("/tmp/ap13-evidence")), evidence_deadline
            )
        self.assertAlmostEqual(evidence_deadline - clock[0], 0.25)
        self.assertEqual(
            wall_deadline - evidence_deadline,
            run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS,
        )
        self.assertIn("launchd containment deadline expired", evidence)
        launch.assert_not_called()

    def timed_out_launchctl_job(
        self, arguments: list[str], command_seconds: float
    ) -> tuple[run_xcode_tests.DirectJob, float, run_xcode_tests.SimulatorLifecycleError]:
        # Runs launchctl_run with the production authentication allowance and
        # returns its job, the seconds from authentication until launchctl_run
        # raised, and the raised error.
        jobs: list[run_xcode_tests.DirectJob] = []
        authenticated_at: list[float] = []
        spawn_direct_job = run_xcode_tests.spawn_direct_job

        def capture_job(
            *args: object, authenticated: Callable[[], None], **kwargs: object
        ) -> object:
            def record_authentication() -> None:
                authenticated_at.append(time.monotonic())
                authenticated()

            job = spawn_direct_job(*args, authenticated=record_authentication, **kwargs)
            jobs.append(job)
            return job

        finish_by = (
            time.monotonic()
            + run_xcode_tests.LAUNCHCTL_AUTHENTICATION_SECONDS
            + command_seconds
        )
        cleanup_by = finish_by + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        with mock.patch.object(run_xcode_tests, "LAUNCHCTL", sys.executable), mock.patch.object(
            run_xcode_tests, "spawn_direct_job", side_effect=capture_job
        ), self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
            run_xcode_tests.launchctl_run(arguments, finish_by, command_seconds, cleanup_by)
        self.assertTrue(authenticated_at, f"the wrapper never authenticated: {raised.exception}")
        return jobs[0], time.monotonic() - authenticated_at[0], raised.exception

    def test_launchctl_timeout_reaps_real_authenticated_process_tree(self) -> None:
        # A 1 s launchctl deadline left the wrapper 0.5 s to authenticate,
        # against a 30 s production allowance, and left the command 0.5 s to
        # build the tree. Loaded hosts timed out before target.pid existed
        # (R54-APB11). The wrapper now gets the production allowance, and the
        # command gets launchctl_run's default 2 s budget from authentication.
        command_seconds = 2.0
        with tempfile.TemporaryDirectory() as directory:
            target_path = Path(directory) / "target.pid"
            child_path = Path(directory) / "child.pid"
            job, commanded, error = self.timed_out_launchctl_job(
                ["-I", "-S", "-c", DETACHED_TREE_TARGET, str(target_path), str(child_path)],
                command_seconds,
            )
            pids = [job.identity.pid, int(target_path.read_text()), int(child_path.read_text())]
        self.assertEqual(str(error), "launchctl timed out")
        self.assertIsInstance(error.__cause__, subprocess.TimeoutExpired)
        self.assertGreater(
            run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS, job.wrapper_reap_seconds
        )
        self.assertGreaterEqual(commanded, command_seconds)
        self.assertLess(
            commanded,
            command_seconds + 0.25 + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS,
        )
        self.assertTrue(all(self.wait_until_process_exits(pid) for pid in pids))

    def test_launchctl_near_deadline_return_reaps_late_descendant(self) -> None:
        source = (
            "import subprocess,sys,time; time.sleep(0.15); "
            "child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'],"
            "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
            "print(child.pid,flush=True)"
        )
        jobs: list[run_xcode_tests.DirectJob] = []
        spawn_direct_job = run_xcode_tests.spawn_direct_job

        def capture_job(*args: object, **kwargs: object) -> object:
            job = spawn_direct_job(*args, **kwargs)
            jobs.append(job)
            return job

        started = time.monotonic()
        command_by = (
            started + run_xcode_tests.LAUNCHCTL_AUTHENTICATION_SECONDS + 0.8
        )
        cleanup_by = command_by + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        with mock.patch.object(run_xcode_tests, "LAUNCHCTL", sys.executable), mock.patch.object(
            run_xcode_tests, "spawn_direct_job", side_effect=capture_job
        ):
            result = run_xcode_tests.launchctl_run(
                ["-c", source], command_by, 0.8, cleanup_by
            )
        child_pid = int(result.stdout.strip())
        target_pid = jobs[0].channel.target.pid if jobs[0].channel.target else -1
        self.assertLess(time.monotonic() - started, 2.0)
        self.assertTrue(all(self.wait_until_process_exits(pid) for pid in (
            jobs[0].identity.pid, target_pid, child_pid,
        )))

    def test_launchctl_retry_bounds_timeout_and_reap_to_one_deadline(self) -> None:
        timeout = subprocess.TimeoutExpired(
            ["launchctl"], run_xcode_tests.LAUNCHCTL_RETRY_SECONDS
        )
        failure = run_xcode_tests.SimulatorLifecycleError("launchctl timed out")
        failure.__cause__ = timeout
        clock = [10.0]

        def launchctl(*arguments: object) -> subprocess.CompletedProcess[str]:
            clock[0] = 13.0
            raise failure

        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(run_xcode_tests, "launchctl_run", side_effect=launchctl) as run:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "launchctl timed out"
            ):
                run_xcode_tests.launchctl_retry(["print", "service"], 13.0)
        run.assert_called_once_with(
            ["print", "service"],
            11.0,
            run_xcode_tests.LAUNCHCTL_RETRY_SECONDS,
            13.0,
        )

    def test_launchctl_retry_requires_authenticated_cleanup_budget(self) -> None:
        deadline = 10.0 + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        with mock.patch.object(
            run_xcode_tests.time, "monotonic", return_value=10.0
        ), mock.patch.object(run_xcode_tests, "launchctl_run") as launch:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "launchd containment deadline expired",
            ):
                run_xcode_tests.launchctl_retry(["print", "service"], deadline)
        launch.assert_not_called()

    def test_launchctl_retry_lets_cleanup_run_to_its_own_deadline(self) -> None:
        cleanup = run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        printed = subprocess.CompletedProcess(["launchctl"], 0, "", "")
        cases = ((13.0 + cleanup, 13.0), (12.5 + cleanup, 12.5), (20.0, 13.0))
        for cleanup_by, command_by in cases:
            with self.subTest(cleanup_by=cleanup_by), mock.patch.object(
                run_xcode_tests.time, "monotonic", return_value=10.0
            ), mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=printed
            ) as run:
                run_xcode_tests.launchctl_retry(
                    ["print", "service"], 13.0, process_cleanup_deadline=cleanup_by
                )
            run.assert_called_once_with(
                ["print", "service"],
                command_by,
                run_xcode_tests.LAUNCHCTL_RETRY_SECONDS,
                cleanup_by,
            )

    def test_containment_handshake_print_cleanup_follows_the_window(self) -> None:
        # R54-APB10: the handshake window is for launchctl authentication and
        # the command. A timed-out print's process cleanup may run after the
        # window, but never past the setup deadline.
        window = run_xcode_tests.CONTAINMENT_HANDSHAKE_SECONDS
        cleanup = run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        printed = subprocess.CompletedProcess(["launchctl"], 0, "\tpid = 4242\n", "")
        wrapper = run_xcode_tests.ProcessIdentity(4242, (10, 20), None)
        cases = (
            (None, 100.0 + window, 100.0 + window + cleanup),
            (100.0 + window + 1.0, 101.0 + window - cleanup, 100.0 + window + 1.0),
            (99.0 + window, 99.0 + window - cleanup, 99.0 + window),
        )
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory), None)
            for setup_deadline, command_by, cleanup_by in cases:
                with self.subTest(setup_deadline=setup_deadline), mock.patch.object(
                    run_xcode_tests.time, "monotonic", return_value=100.0
                ), mock.patch.object(
                    run_xcode_tests, "wait_for_containment_sidecar", return_value="sidecar"
                ), mock.patch.object(
                    run_xcode_tests, "launchctl_run", return_value=printed
                ) as run, mock.patch.object(
                    run_xcode_tests,
                    "inspect_launchd_service_containment",
                    return_value=(wrapper, 88, 77),
                ):
                    result = run_xcode_tests.await_containment_handshake(job, setup_deadline)
                self.assertEqual(result, ("sidecar", 88, wrapper))
                run.assert_called_once_with(
                    ["print", job.service],
                    command_by,
                    run_xcode_tests.LAUNCHCTL_RETRY_SECONDS,
                    cleanup_by,
                )

    def test_launchctl_timeout_cleanup_failure_takes_precedence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = direct_job(Path(directory) / "job")
            job.root.mkdir()
            job.stdout_path.write_text("partial", encoding="utf-8")
            job.stderr_path.write_text("", encoding="utf-8")
            cleanup_error = run_xcode_tests.SimulatorLifecycleError(
                "direct process cleanup incomplete"
            )
            with mock.patch.object(
                run_xcode_tests,
                "spawn_direct_job",
                side_effect=authenticated_direct_spawn(job),
            ), mock.patch.object(
                run_xcode_tests, "wait_for_direct_status", return_value=None
            ), mock.patch.object(
                run_xcode_tests, "cleanup_direct_job", side_effect=cleanup_error
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "launchctl timeout cleanup failed: direct process cleanup incomplete",
                ) as raised:
                    run_xcode_tests.launchctl_run([], launchctl_test_deadline(), 0.2)
        self.assertIsInstance(
            raised.exception.__cause__, run_xcode_tests.SimulatorLifecycleError
        )

    def test_launchctl_success_requires_complete_direct_cleanup(self) -> None:
        job = direct_job(Path("/tmp/ap12-launchctl-success"))
        completion = run_xcode_tests.DirectCompletion(
            0, "service stopped", "", "direct process cleanup incomplete"
        )
        with mock.patch.object(
            run_xcode_tests,
            "spawn_direct_job",
            side_effect=authenticated_direct_spawn(job),
        ), mock.patch.object(
            run_xcode_tests, "complete_direct_job", return_value=completion
        ):
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError,
                "launchctl process cleanup failed: direct process cleanup incomplete",
            ):
                run_xcode_tests.launchctl_run([], launchctl_test_deadline(), 0.2)

    def test_launchctl_failure_cleanup_evidence_blocks_absence_match(self) -> None:
        job = direct_job(Path("/tmp/ap12-launchctl-failure"))
        completion = run_xcode_tests.DirectCompletion(
            113,
            "",
            "Could not find service\n",
            "direct process cleanup incomplete",
        )
        with mock.patch.object(
            run_xcode_tests,
            "spawn_direct_job",
            side_effect=authenticated_direct_spawn(job),
        ), mock.patch.object(
            run_xcode_tests, "complete_direct_job", return_value=completion
        ):
            result = run_xcode_tests.launchctl_run([], launchctl_test_deadline(), 0.2)
        self.assertEqual(result.returncode, 113)
        self.assertIn("launchctl process cleanup failed", result.stderr)
        self.assertFalse(run_xcode_tests.bootout_result_is_absent(result))

    def test_launchctl_preserves_authenticated_target_exec_generations(self) -> None:
        wrapper = darwin_direct_identity(800, 8, 7000000)
        before_exec = darwin_direct_identity(900, 10, 7100837)
        after_exec = darwin_direct_identity(900, 10, 7100840)
        channel = run_xcode_tests.DirectChannel(-1, b"key")
        for event, identity in (
            ("wrapper", wrapper),
            ("target", before_exec),
            ("target-exec", after_exec),
        ):
            apply_authenticated_direct_payload(
                channel,
                {"event": event, "identity": run_xcode_tests.identity_payload(identity)},
            )
        job = run_xcode_tests.DirectJob(
            Path("/tmp/ap12-launchctl"), Path("/dev/null"), Path("/dev/null"),
            mock.Mock(spec=subprocess.Popen), wrapper, channel,
        )

        def complete(candidate: run_xcode_tests.DirectJob, *_: object) -> object:
            self.assertEqual(candidate.channel.target_identities, {before_exec, after_exec})
            return run_xcode_tests.DirectCompletion(0, "", "", None)

        with mock.patch.object(
            run_xcode_tests,
            "spawn_direct_job",
            side_effect=authenticated_direct_spawn(job),
        ), mock.patch.object(
            run_xcode_tests, "complete_direct_job", side_effect=complete
        ):
            result = run_xcode_tests.launchctl_run([], launchctl_test_deadline(), 0.2)
        self.assertEqual(result.returncode, 0)

    def test_launchctl_accepts_slow_authentication_before_command_budget(self) -> None:
        job = direct_job(Path("/tmp/ap12-launchctl-authentication"))
        clock = [10.0]

        def spawn(*_arguments: object, **options: object) -> run_xcode_tests.DirectJob:
            clock[0] = 12.25
            callback = options["authenticated"]
            assert callable(callback)
            callback()
            return job

        completion = run_xcode_tests.DirectCompletion(0, "", "", None)
        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(
            run_xcode_tests, "spawn_direct_job", side_effect=spawn
        ), mock.patch.object(
            run_xcode_tests, "complete_direct_job", return_value=completion
        ) as complete:
            run_xcode_tests.launchctl_run([], 15.0, 1.0, 17.0)
        complete.assert_called_once_with(job, 1.0, 15.25, 2.0)

    def test_bootout_reserves_full_direct_authentication_after_drain(self) -> None:
        job = direct_job(Path("/tmp/ap12-bootout-authentication"))
        clock = [10.0]
        authentication_windows: list[float] = []

        def spawn(*arguments: object, **options: object) -> object:
            deadline, cleanup_reserve = arguments[1:3]
            assert isinstance(deadline, float)
            assert isinstance(cleanup_reserve, float)
            authenticate_by = deadline - cleanup_reserve
            authentication_windows.append(authenticate_by - clock[0])
            clock[0] = authenticate_by
            callback = options.get("authenticated")
            assert callable(callback)
            callback()
            return job

        completion = run_xcode_tests.DirectCompletion(0, "", "", None)
        bootout_by = clock[0] + run_xcode_tests.CONTAINMENT_BOOTOUT_RESERVE_SECONDS
        cleanup_by = bootout_by + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(
            run_xcode_tests, "spawn_direct_job", side_effect=spawn
        ), mock.patch.object(
            run_xcode_tests, "complete_direct_job", return_value=completion
        ) as complete:
            run_xcode_tests.bootout_job(launchd_job(job.root), bootout_by, cleanup_by)
        self.assertEqual(
            authentication_windows,
            [run_xcode_tests.DIRECT_WRAPPER_HANDSHAKE_SECONDS],
        )
        complete.assert_called_once_with(job, 1.5, cleanup_by, 2.0)

    def test_absence_reserves_full_direct_authentication_after_bootout(self) -> None:
        job = direct_job(Path("/tmp/ap12-absence-authentication"))
        clock = [10.0]
        authentication_windows: list[float] = []

        def spawn(*arguments: object, **options: object) -> object:
            deadline, cleanup_reserve = arguments[1:3]
            assert isinstance(deadline, float)
            assert isinstance(cleanup_reserve, float)
            authenticate_by = deadline - cleanup_reserve
            authentication_windows.append(authenticate_by - clock[0])
            clock[0] = authenticate_by
            callback = options.get("authenticated")
            assert callable(callback)
            callback()
            return job

        completion = run_xcode_tests.DirectCompletion(
            113, "", "Could not find service\n", None
        )
        confirmation_by = clock[0] + run_xcode_tests.CONTAINMENT_ABSENCE_RESERVE_SECONDS
        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
        ), mock.patch.object(
            run_xcode_tests, "spawn_direct_job", side_effect=spawn
        ), mock.patch.object(
            run_xcode_tests, "complete_direct_job", return_value=completion
        ) as complete:
            run_xcode_tests.confirm_job_absent(
                launchd_job(job.root), confirmation_by
            )
        self.assertEqual(
            authentication_windows,
            [run_xcode_tests.DIRECT_WRAPPER_HANDSHAKE_SECONDS],
        )
        complete.assert_called_once_with(job, 1.0, confirmation_by, 2.0)

    def test_launchctl_fails_closed_on_direct_identity_setup_error(self) -> None:
        failure = run_xcode_tests.SimulatorLifecycleError(
            "forged direct wrapper identity"
        )
        with mock.patch.object(
            run_xcode_tests, "spawn_direct_job", side_effect=failure
        ), mock.patch.object(run_xcode_tests, "complete_direct_job") as complete:
            with self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
                run_xcode_tests.launchctl_run([], launchctl_test_deadline(), 0.2)
        self.assertIs(raised.exception, failure)
        complete.assert_not_called()

    def test_darwin_timeout_survives_coalition_cleanup_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            job = launchd_job(root / "job")
            job.root.mkdir()
            job.stderr_path.write_text("command stalled\n", encoding="utf-8")
            cleanup_error = run_xcode_tests.SimulatorLifecycleError(
                "coalition cleanup incomplete"
            )
            live_tracked_child(self)
            with mock.patch.object(
                run_xcode_tests.sys, "platform", "darwin"
            ), mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "wait_for_job_status", return_value=None
            ), mock.patch.object(
                run_xcode_tests, "lifecycle_cleanup_error", side_effect=cleanup_error
            ) as cleanup, mock.patch.object(
                run_xcode_tests, "bootout_job_label"
            ) as label:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "wait-for-simulator-boot timed out after 120s",
                ) as raised:
                    run_xcode_tests.lifecycle_command(
                        args, "wait-for-simulator-boot", ["stalled"]
                    )
            evidence = (args.diagnostics_dir / "simulator-lifecycle.log").read_text()
            self.assertFalse(job.root.exists())
        self.assertIsInstance(raised.exception.__cause__, subprocess.TimeoutExpired)
        self.assertIn("coalition cleanup error: coalition cleanup incomplete", evidence)
        cleanup.assert_called_once_with(job, None, True)
        label.assert_called_once_with(job, None)

    def test_darwin_command_nonzero_wins_over_coalition_cleanup_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            job = launchd_job(root / "job")
            job.root.mkdir()
            job.stderr_path.write_text("target failed\n", encoding="utf-8")
            cleanup_error = run_xcode_tests.SimulatorLifecycleError(
                "coalition cleanup incomplete"
            )
            live_tracked_child(self)
            with mock.patch.object(
                run_xcode_tests.sys, "platform", "darwin"
            ), mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "wait_for_job_status", return_value=7
            ), mock.patch.object(
                run_xcode_tests, "lifecycle_cleanup_error", side_effect=cleanup_error
            ) as cleanup, mock.patch.object(
                run_xcode_tests, "bootout_job_label"
            ) as label:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "probe exited 7"
                ):
                    run_xcode_tests.lifecycle_command(args, "probe", ["target"])
            evidence = (args.diagnostics_dir / "simulator-lifecycle.log").read_text()
            self.assertFalse(job.root.exists())
        self.assertIn("coalition cleanup error: coalition cleanup incomplete", evidence)
        cleanup.assert_called_once_with(job, None, False)
        label.assert_called_once_with(job, None)

    def test_successful_lifecycle_fails_closed_on_cleanup_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = direct_job(Path(directory) / "job")
            job.root.mkdir()
            cleanup_error = run_xcode_tests.SimulatorLifecycleError(
                "direct process cleanup incomplete"
            )
            with mock.patch.object(
                run_xcode_tests, "spawn_direct_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "wait_for_direct_status", return_value=0
            ), mock.patch.object(
                run_xcode_tests, "cleanup_direct_job", side_effect=cleanup_error
            ) as cleanup:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "cleanup incomplete"
                ):
                    run_xcode_tests.direct_lifecycle_process(["target"], 1, None)
        cleanup.assert_called_once_with(job, None, False)
        self.assertFalse(job.root.exists())

    def test_successful_lifecycle_fails_closed_on_root_removal_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = direct_job(Path(directory) / "job")
            job.root.mkdir()
            with mock.patch.object(
                run_xcode_tests, "spawn_direct_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "wait_for_direct_status", return_value=0
            ), mock.patch.object(
                run_xcode_tests, "cleanup_direct_job"
            ) as cleanup, mock.patch.object(
                run_xcode_tests.shutil, "rmtree", side_effect=OSError("root busy")
            ) as remove:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "job root removal failed: root busy",
                ):
                    run_xcode_tests.direct_lifecycle_process(["target"], 1, None)
        cleanup.assert_called_once_with(job, None, False)
        remove.assert_called_once_with(job.root)

    def test_direct_status_failure_preserves_primary_and_cleanup_errors(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = direct_job(Path(directory) / "job")
            job.root.mkdir()
            primary = run_xcode_tests.SimulatorLifecycleError(
                "invalid direct channel message"
            )
            cleanup_error = run_xcode_tests.SimulatorLifecycleError(
                "direct process cleanup incomplete"
            )
            with mock.patch.object(
                run_xcode_tests, "spawn_direct_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "wait_for_direct_status", side_effect=primary
            ), mock.patch.object(
                run_xcode_tests, "cleanup_direct_job", side_effect=cleanup_error
            ) as cleanup:
                with self.assertRaises(
                    run_xcode_tests.SimulatorLifecycleError
                ) as raised:
                    run_xcode_tests.direct_lifecycle_process(["target"], 1, None)
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary), "invalid direct channel message")
        self.assertIn(
            "direct cleanup error: direct process cleanup incomplete",
            exception_evidence(primary),
        )
        cleanup.assert_called_once_with(job, None, True)
        self.assertFalse(job.root.exists())

    def test_darwin_lifecycle_selects_launchd_coalition(self) -> None:
        # Round-51: darwin keeps launchd containment only while our own
        # tracked children are live; preflight with an empty table goes
        # direct (see test_darwin_preflight_without_tracked_children).
        live_tracked_child(self)
        expected = run_xcode_tests.LifecycleOutcome(["target"], 0, "contained\n", "")
        with mock.patch.object(
            run_xcode_tests.sys, "platform", "darwin"
        ), mock.patch.object(
            run_xcode_tests, "contained_lifecycle_process", return_value=expected
        ) as contained, mock.patch.object(
            run_xcode_tests, "direct_lifecycle_process"
        ) as direct:
            result = run_xcode_tests.lifecycle_process(["target"], 1, None)
        self.assertIs(result, expected)
        contained.assert_called_once_with(["target"], 1, None)
        direct.assert_not_called()

    def test_darwin_lifecycle_fails_closed_on_coalition_cleanup_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory) / "job")
            job.root.mkdir()
            failure = run_xcode_tests.SimulatorLifecycleError("coalition drain failed")
            with mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ) as contained, mock.patch.object(
                run_xcode_tests, "wait_for_job_status", return_value=0
            ), mock.patch.object(
                run_xcode_tests, "lifecycle_cleanup_error", side_effect=failure
            ) as cleanup, mock.patch.object(
                run_xcode_tests, "bootout_job_label"
            ) as label:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "coalition drain failed"
                ):
                    run_xcode_tests.contained_lifecycle_process(["target"], 1, None)
            self.assertFalse(job.root.exists())
        contained.assert_called_once_with(
            ["target"],
            False,
            None,
            bootstrap_maximum=run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS,
            cleanup_reserve=run_xcode_tests.LIFECYCLE_CLEANUP_SECONDS,
        )
        cleanup.assert_called_once_with(job, None, False)
        label.assert_called_once_with(job, None)

    def test_darwin_prelaunch_containment_failure_has_no_direct_fallback(self) -> None:
        failure = run_xcode_tests.SimulatorLifecycleError("bootstrap failed")
        live_tracked_child(self)
        with mock.patch.object(run_xcode_tests.sys, "platform", "darwin"), mock.patch.object(
            run_xcode_tests, "contained_lifecycle_process", side_effect=failure
        ) as contained, mock.patch.object(
            run_xcode_tests, "direct_lifecycle_process"
        ) as direct:
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "bootstrap failed"
            ) as raised:
                run_xcode_tests.lifecycle_process(["target"], 1, None)
        self.assertIs(raised.exception, failure)
        contained.assert_called_once_with(["target"], 1, None)
        direct.assert_not_called()

    def test_darwin_preflight_fails_closed_on_launchctl_failures(self) -> None:
        failures = (
            "launchctl timed out",
            "launchctl timeout cleanup failed: launchctl process identity unavailable",
            "launchd bootstrap exited 5: permission denied",
        )
        for detail in failures:
            with self.subTest(detail=detail), tempfile.TemporaryDirectory() as directory:
                args = simulator_args(Path(directory))
                args.diagnostics_dir.mkdir()
                failure = run_xcode_tests.SimulatorLifecycleError(detail)
                live_tracked_child(self)
                with mock.patch.object(
                    run_xcode_tests.sys, "platform", "darwin"
                ), mock.patch.object(
                    run_xcode_tests,
                    "contained_lifecycle_process",
                    side_effect=failure,
                ) as launchd, mock.patch.object(
                    run_xcode_tests, "direct_lifecycle_process"
                ) as direct:
                    with self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
                        run_xcode_tests.lifecycle_command(
                            args, "hosted-preflight", ["target"]
                        )
            self.assertIs(raised.exception, failure)
            launchd.assert_called_once_with(["target"], 120, None)
            direct.assert_not_called()
            self.assertFalse((args.diagnostics_dir / "simulator-lifecycle.log").exists())

    def test_darwin_preflight_without_tracked_children_avoids_launchd(self) -> None:
        self.assertFalse(run_xcode_tests.tracked_children_live())
        expected = run_xcode_tests.LifecycleOutcome(["target"], 0, "direct\n", "")
        with mock.patch.object(
            run_xcode_tests.sys, "platform", "darwin"
        ), mock.patch.object(
            run_xcode_tests, "direct_lifecycle_process", return_value=expected
        ) as direct, mock.patch.object(
            run_xcode_tests, "contained_lifecycle_process"
        ) as contained, mock.patch.object(
            run_xcode_tests, "launchctl_run", side_effect=AssertionError("launchctl")
        ) as launchctl, mock.patch.object(
            run_xcode_tests, "spawn_contained_job", side_effect=AssertionError("contained")
        ) as spawn:
            result = run_xcode_tests.lifecycle_process(["target"], 1, None)
        self.assertIs(result, expected)
        direct.assert_called_once_with(["target"], 1, None)
        contained.assert_not_called()
        launchctl.assert_not_called()
        spawn.assert_not_called()

    def test_darwin_preflight_with_tracked_children_still_contains(self) -> None:
        live_tracked_child(self)
        expected = run_xcode_tests.LifecycleOutcome(["target"], 0, "contained\n", "")
        with mock.patch.object(
            run_xcode_tests.sys, "platform", "darwin"
        ), mock.patch.object(
            run_xcode_tests, "contained_lifecycle_process", return_value=expected
        ) as contained, mock.patch.object(
            run_xcode_tests, "direct_lifecycle_process"
        ) as direct:
            result = run_xcode_tests.lifecycle_process(["target"], 1, None)
        self.assertIs(result, expected)
        contained.assert_called_once_with(["target"], 1, None)
        direct.assert_not_called()

    def test_tracked_children_proof_of_absence_needs_no_launchctl(self) -> None:
        exited = mock.Mock(spec=subprocess.Popen)
        exited.poll.return_value = 0
        run_xcode_tests.track_direct_child(exited)
        self.addCleanup(run_xcode_tests.untrack_direct_child, exited)
        with mock.patch.object(
            run_xcode_tests, "launchctl_run", side_effect=AssertionError("launchctl")
        ):
            self.assertFalse(run_xcode_tests.tracked_children_live())
            self.assertFalse(run_xcode_tests.tracked_children_live())

    def test_tracked_children_poll_failure_fails_closed(self) -> None:
        broken = mock.Mock(spec=subprocess.Popen)
        broken.poll.side_effect = OSError("poll unavailable")
        run_xcode_tests.track_direct_child(broken)
        self.addCleanup(run_xcode_tests.untrack_direct_child, broken)
        with mock.patch.object(
            run_xcode_tests, "launchctl_run", side_effect=AssertionError("launchctl")
        ):
            self.assertTrue(run_xcode_tests.tracked_children_live())

    def test_contained_teardown_releases_tracked_job(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory) / "job")
            run_xcode_tests.track_contained_job(job)
            self.assertTrue(run_xcode_tests.tracked_children_live())
            with mock.patch.object(
                run_xcode_tests, "record_containment_finalization"
            ):
                run_xcode_tests.abort_containment_handshake(job, None, None)
            self.assertFalse(run_xcode_tests.tracked_children_live())

    def test_direct_spawn_failure_leaves_no_tracked_child(self) -> None:
        failure = run_xcode_tests.SimulatorLifecycleError("wrapper stalled")
        with mock.patch.object(
            run_xcode_tests, "prepare_direct_job", side_effect=failure
        ):
            with self.assertRaises(run_xcode_tests.SimulatorLifecycleError):
                run_xcode_tests.spawn_direct_job(["target"], None)
        self.assertFalse(run_xcode_tests.tracked_children_live())

    def test_direct_handshake_failure_releases_tracked_child(self) -> None:
        process = mock.Mock(spec=subprocess.Popen)
        process.poll.return_value = None
        pending = run_xcode_tests.PendingDirectJob(
            Path("/nonexistent-root"),
            Path("/nonexistent-root/stdout.log"),
            Path("/nonexistent-root/stderr.log"),
            process,
            run_xcode_tests.DirectChannel(-1, b"0123456789abcdef0123456789abcdef"),
            -1,
        )
        failure = run_xcode_tests.SimulatorLifecycleError("wrapper stalled")
        with mock.patch.object(
            run_xcode_tests, "prepare_direct_job", return_value=pending
        ), mock.patch.object(
            run_xcode_tests, "await_direct_identity", side_effect=failure
        ):
            with self.assertRaises(run_xcode_tests.SimulatorLifecycleError):
                run_xcode_tests.spawn_direct_job(["target"], None)
        self.assertFalse(run_xcode_tests.tracked_children_live())

    def test_successful_lifecycle_requires_launchd_absence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory) / "job")
            job.root.mkdir()
            job.stdout_path.write_text("contained\n", encoding="utf-8")
            cleanup_error = "bootout failed: permission denied"
            with mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "wait_for_job_status", return_value=0
            ), mock.patch.object(
                run_xcode_tests, "lifecycle_cleanup_error", return_value=cleanup_error
            ) as cleanup, mock.patch.object(
                run_xcode_tests, "bootout_job_label"
            ) as label:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "bootout failed: permission denied",
                ):
                    run_xcode_tests.contained_lifecycle_process(["target"], 1, None)
            self.assertFalse(job.root.exists())
        cleanup.assert_called_once_with(job, None, False)
        label.assert_called_once_with(job, None)

    def containment_cleanup_operations(
        self,
    ) -> tuple[
        tuple[str, Callable[[run_xcode_tests.LaunchdJob], object]], ...
    ]:
        return (
            (
                "lifecycle",
                lambda job: run_xcode_tests.lifecycle_cleanup_error(job, None, False),
            ),
            (
                "contained",
                lambda job: run_xcode_tests.cleanup_contained_job(job, None, False),
            ),
            (
                "handshake",
                lambda job: run_xcode_tests.abort_containment_handshake(
                    job, 77, None
                ),
            ),
        )

    def cleanup_operation_result(
        self,
        operation: Callable[[run_xcode_tests.LaunchdJob], object],
        job: run_xcode_tests.LaunchdJob,
    ) -> str | None:
        try:
            result = operation(job)
        except run_xcode_tests.SimulatorLifecycleError as error:
            return exception_evidence(error)
        return result if isinstance(result, str) else None

    def hosted_cleanup_deadlines(
        self, sidecar: str | None, caller_deadline: float | None = None
    ) -> tuple[list[float], dict[str, object]]:
        clock = [10.0]
        signal_deadlines: list[float] = []
        deadlines: dict[str, object] = {}

        def signal_members(
            _coalition_id: int, _requested: signal.Signals, deadline: float
        ) -> None:
            signal_deadlines.append(deadline)
            clock[0] += 0.2
            if clock[0] >= deadline:
                raise run_xcode_tests.SimulatorLifecycleError(
                    "Darwin coalition census deadline expired"
                )

        def capture(name: str) -> object:
            def operation(
                _value: object,
                deadline: float,
                process_cleanup_deadline: float | None = None,
            ) -> None:
                deadlines[name] = deadline
                if name == "bootout" and process_cleanup_deadline is not None:
                    deadlines["bootout_cleanup"] = process_cleanup_deadline

            return operation

        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            if sidecar is not None:
                job.coalition_path.write_text(sidecar, encoding="utf-8")
            with mock.patch.object(
                run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
            ), mock.patch.object(
                run_xcode_tests, "signal_coalition_members", side_effect=signal_members
            ), mock.patch.object(
                run_xcode_tests, "pause_before_cleanup"
            ), mock.patch.object(
                run_xcode_tests, "drain_coalition", side_effect=capture("drain")
            ), mock.patch.object(
                run_xcode_tests, "bootout_job", side_effect=capture("bootout")
            ), mock.patch.object(
                run_xcode_tests, "confirm_job_absent", side_effect=capture("confirm")
            ), forbid_coalition_census():
                run_xcode_tests.cleanup_contained_job(job, caller_deadline, False)
        return signal_deadlines, deadlines

    def test_hosted_cleanup_paths_receive_bounded_census_budget(self) -> None:
        caller_deadline = 10.0 + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
        cases = {
            "descendant": ('{"resource_coalition_id":77}', caller_deadline),
            "sidecar-missing-0": (None, caller_deadline),
            "sidecar-missing-4": (None, caller_deadline),
            "sidecar-corrupt-0": ("not-json", caller_deadline),
            "sidecar-corrupt-3": ("not-json", caller_deadline),
            "sidecar-corrupt-4": ("not-json", caller_deadline),
            "sidecar-forged-1": ('{"resource_coalition_id":999}', caller_deadline),
            "sidecar-forged-2": ('{"resource_coalition_id":999}', caller_deadline),
            "successful-target": ('{"resource_coalition_id":77}', caller_deadline),
        }
        for name, (sidecar, caller_deadline) in cases.items():
            with self.subTest(path=name):
                with mock.patch.object(
                    run_xcode_tests,
                    "CONTAINED_JOB_CLEANUP_SECONDS",
                    run_xcode_tests.CLEANUP_RESERVE_SECONDS,
                ), self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "Darwin coalition census deadline expired",
                ):
                    self.hosted_cleanup_deadlines(sidecar, caller_deadline)
                signal_deadlines, deadlines = self.hosted_cleanup_deadlines(
                    sidecar, caller_deadline
                )
                expected = run_xcode_tests.containment_cleanup_deadlines(
                    caller_deadline
                )
                self.assertTrue(signal_deadlines)
                self.assertTrue(
                    all(deadline == expected.signal_by for deadline in signal_deadlines)
                )
                self.assertEqual(deadlines["drain"], expected.drain_by)
                self.assertEqual(deadlines["bootout"], expected.bootout_by)
                self.assertEqual(
                    deadlines["bootout_cleanup"], expected.bootout_cleanup_by
                )
                self.assertEqual(deadlines["confirm"], expected.confirmation_by)

    def test_contained_cleanup_budget_obeys_caller_deadline(self) -> None:
        caller_deadline = 10.0 + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
        signal_deadlines, deadlines = self.hosted_cleanup_deadlines(
            '{"resource_coalition_id":77}', caller_deadline
        )
        expected = run_xcode_tests.containment_cleanup_deadlines(caller_deadline)
        self.assertTrue(signal_deadlines)
        self.assertTrue(
            all(deadline == expected.signal_by for deadline in signal_deadlines)
        )
        self.assertEqual(deadlines["drain"], expected.drain_by)
        self.assertEqual(deadlines["bootout"], expected.bootout_by)
        self.assertEqual(deadlines["bootout_cleanup"], expected.bootout_cleanup_by)
        self.assertEqual(deadlines["confirm"], caller_deadline)

    def expired_drain_finalization(
        self,
        operation: Callable[[run_xcode_tests.LaunchdJob], object],
        bootout_times_out: bool,
    ) -> tuple[str | None, dict[str, float], mock.Mock]:
        clock = [10.0]
        budgets: dict[str, float] = {}

        def drain(_coalition_id: int, deadline: float) -> None:
            clock[0] = deadline + 0.000001
            raise run_xcode_tests.SimulatorLifecycleError("descendants remained")

        def complete(
            _job: object,
            timeout: float,
            _deadline: float,
            cleanup_reserve: float,
        ) -> run_xcode_tests.DirectCompletion:
            budgets["bootout"] = timeout
            clock[0] += timeout
            if bootout_times_out:
                budgets["termination"] = cleanup_reserve
                clock[0] += cleanup_reserve
                return run_xcode_tests.DirectCompletion(None, "", "", None)
            return run_xcode_tests.DirectCompletion(0, "", "", None)

        def confirm_absence(
            arguments: list[str], deadline: float
        ) -> subprocess.CompletedProcess[str]:
            budgets["absence"] = deadline - clock[0]
            return subprocess.CompletedProcess(arguments, 113, "", "Could not find service")

        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
            ), mock.patch.object(
                run_xcode_tests, "cleanup_coalition_id", return_value=77
            ), mock.patch.object(
                run_xcode_tests, "signal_coalition_members"
            ), mock.patch.object(
                run_xcode_tests, "pause_before_cleanup"
            ), mock.patch.object(
                run_xcode_tests, "drain_coalition", side_effect=drain
            ), mock.patch.object(
                run_xcode_tests,
                "spawn_direct_job",
                side_effect=authenticating_bootout_spawn(clock),
            ) as launch, mock.patch.object(
                run_xcode_tests, "complete_direct_job", side_effect=complete
            ), mock.patch.object(
                run_xcode_tests, "launchctl_retry", side_effect=confirm_absence
            ), mock.patch.object(
                run_xcode_tests, "coalition_members", return_value=[]
            ) as census:
                result = self.cleanup_operation_result(operation, job)
                budgets["vacancy"] = census.call_args.args[1] - clock[0]
        return result, budgets, launch

    def assert_expired_drain_preserves_finalization(
        self,
        operation: Callable[[run_xcode_tests.LaunchdJob], object],
        bootout_times_out: bool,
    ) -> None:
        result, budgets, launch = self.expired_drain_finalization(
            operation, bootout_times_out
        )
        expected = "coalition drain failed: descendants remained"
        if bootout_times_out:
            expected += "; bootout failed: launchctl timed out"
        self.assertEqual(result, expected)
        self.assertGreater(budgets["bootout"], 0)
        self.assertLessEqual(
            budgets["bootout"], run_xcode_tests.CONTAINMENT_BOOTOUT_RESERVE_SECONDS
        )
        if bootout_times_out:
            self.assertAlmostEqual(
                budgets["termination"],
                run_xcode_tests.CONTAINMENT_BOOTOUT_CLEANUP_RESERVE_SECONDS,
            )
            self.assertAlmostEqual(
                budgets["absence"],
                run_xcode_tests.CONTAINMENT_ABSENCE_RESERVE_SECONDS,
            )
        else:
            self.assertNotIn("absence", budgets)
        launch.assert_called_once()
        self.assertEqual(launch.call_args.args[0][1], "bootout")
        self.assertGreater(budgets["vacancy"], 0)

    def test_lifecycle_cleanup_drains_live_coalition_before_bootout(self) -> None:
        events: list[str] = []
        coalition_live = True

        def bootout(*_args: object) -> None:
            events.append("bootout")
            if coalition_live:
                raise run_xcode_tests.SimulatorLifecycleError("launchctl timed out")

        def drain(*_args: object) -> None:
            nonlocal coalition_live
            events.append("drain")
            coalition_live = False

        def confirm_absence(*_args: object) -> None:
            events.append("confirm")
            self.assertFalse(coalition_live)

        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "cleanup_coalition_id", return_value=77
            ), mock.patch.object(run_xcode_tests, "signal_coalition_members"), mock.patch.object(
                run_xcode_tests,
                "drain_coalition",
                side_effect=drain,
            ), mock.patch.object(
                run_xcode_tests, "bootout_job", side_effect=bootout
            ), mock.patch.object(
                run_xcode_tests, "confirm_job_absent", side_effect=confirm_absence
            ):
                cleanup_error = run_xcode_tests.lifecycle_cleanup_error(job, None, False)
        self.assertIsNone(cleanup_error)
        self.assertEqual(events, ["drain", "bootout", "confirm"])

    def test_cleanup_paths_report_all_finalization_errors(self) -> None:
        events: list[str] = []
        for name, operation in self.containment_cleanup_operations():
            events.clear()
            with self.subTest(path=name), tempfile.TemporaryDirectory() as directory:
                job = launchd_job(Path(directory))
                with mock.patch.object(
                    run_xcode_tests, "cleanup_coalition_id", return_value=77
                ), mock.patch.object(
                    run_xcode_tests, "signal_coalition_members"
                ), mock.patch.object(
                    run_xcode_tests, "pause_before_cleanup"
                ), mock.patch.object(
                    run_xcode_tests,
                    "drain_coalition",
                    side_effect=recording_failure(events, "drain", "descendants remained"),
                ), mock.patch.object(
                    run_xcode_tests,
                    "bootout_job",
                    side_effect=recording_failure(
                        events, "bootout", "bootout permission denied"
                    ),
                ), mock.patch.object(
                    run_xcode_tests,
                    "confirm_job_absent",
                    side_effect=recording_failure(
                        events, "confirm", "absence permission denied"
                    ),
                ), mock.patch.object(
                    run_xcode_tests,
                    "require_vacated_coalition",
                    side_effect=recording_failure(events, "vacancy", "member survived"),
                ):
                    cleanup_error = self.cleanup_operation_result(operation, job)
            self.assertEqual(
                cleanup_error,
                "coalition drain failed: descendants remained; "
                "bootout failed: bootout permission denied; "
                "absence confirmation failed: absence permission denied; "
                "coalition vacancy check failed: member survived",
            )
            self.assertEqual(events, ["drain", "bootout", "confirm", "vacancy"])

    def test_missing_coalition_still_aggregates_finalization_failures(self) -> None:
        events: list[str] = []

        def fail(phase: str, detail: str) -> Callable[..., None]:
            def operation(*_args: object) -> None:
                events.append(phase)
                raise run_xcode_tests.SimulatorLifecycleError(detail)

            return operation

        for name, operation in self.containment_cleanup_operations()[:2]:
            events.clear()
            with self.subTest(path=name), tempfile.TemporaryDirectory() as directory:
                job = launchd_job(Path(directory), None)
                with mock.patch.object(
                    run_xcode_tests, "bootout_job", side_effect=fail("bootout", "denied")
                ), mock.patch.object(
                    run_xcode_tests,
                    "confirm_job_absent",
                    side_effect=fail("confirm", "still loaded"),
                ), mock.patch.object(run_xcode_tests, "drain_coalition") as drain:
                    cleanup_error = self.cleanup_operation_result(operation, job)
            self.assertEqual(
                cleanup_error,
                "contained coalition identity unavailable; containment finalization "
                "failed: bootout failed: denied; absence confirmation failed: still loaded",
            )
            self.assertEqual(events, ["bootout", "confirm"])
            drain.assert_not_called()

    def test_cleanup_attempts_unload_and_absence_after_drain_failure(self) -> None:
        events: list[str] = []
        drain_failure = run_xcode_tests.SimulatorLifecycleError("descendants remained")

        def capture(name: str, failure: Exception | None = None) -> object:
            def operation(*_args: object) -> None:
                events.append(name)
                if failure is not None:
                    raise failure

            return operation

        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "cleanup_coalition_id", return_value=77
            ), mock.patch.object(run_xcode_tests, "signal_coalition_members"), mock.patch.object(
                run_xcode_tests, "pause_before_cleanup"
            ), mock.patch.object(
                run_xcode_tests,
                "drain_coalition",
                side_effect=capture("drain", drain_failure),
            ), mock.patch.object(
                run_xcode_tests, "bootout_job", side_effect=capture("bootout")
            ), mock.patch.object(
                run_xcode_tests,
                "confirm_job_absent",
                side_effect=capture("confirm"),
            ), mock.patch.object(
                run_xcode_tests,
                "require_vacated_coalition",
                side_effect=capture("vacancy"),
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "coalition drain failed: descendants remained",
                ):
                    run_xcode_tests.cleanup_contained_job(job, None, False)
        self.assertEqual(events, ["drain", "bootout", "confirm", "vacancy"])

    def refusing_cleanup_deadlines(
        self, *_args: object
    ) -> run_xcode_tests.ContainmentCleanupDeadlines:
        now = time.monotonic()
        return run_xcode_tests.ContainmentCleanupDeadlines(
            now + 0.3, now + 0.45, now + 0.5, now + 0.55, now + 2
        )

    def refusing_cleanup_error(
        self, libproc: RefusingLibproc, bootout: Callable[..., object]
    ) -> str:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with refusing_coalition(libproc), mock.patch.object(
                run_xcode_tests,
                "containment_cleanup_deadlines",
                side_effect=self.refusing_cleanup_deadlines,
            ), mock.patch.object(
                run_xcode_tests, "pause_before_cleanup"
            ), mock.patch.object(
                run_xcode_tests, "bootout_job", side_effect=bootout
            ), mock.patch.object(
                run_xcode_tests, "confirm_job_absent"
            ) as confirm, mock.patch.object(
                run_xcode_tests, "COALITION_VACANCY_WAIT_SECONDS", 0.02
            ), self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
                run_xcode_tests.cleanup_contained_job(job, None, False)
        confirm.assert_called_once()
        requested = [signal.SIGINFO, signal.SIGINT, signal.SIGTERM, signal.SIGKILL]
        self.assertEqual(libproc.delivered, [(2222, phase) for phase in requested])
        message = str(raised.exception)
        for phase in requested[:3]:
            self.assertIn(
                f"{phase.name} signal failed: identity-bound coalition signal "
                f"failed: {signaller_text()}: {refusal_detail(3333, phase)}; ",
                message,
            )
        self.assertRegex(
            message,
            r"; coalition drain failed: (coalition cleanup incomplete|Darwin "
            r"coalition (census|member lookup) deadline expired); "
            + re.escape(
                f"{signaller_text()}: {refusal_detail(3333, signal.SIGKILL)}"
            ),
        )
        return message

    def test_contained_cleanup_names_member_that_survives_bootout(self) -> None:
        # Hosted run 40834751768 left xcodebuild alive after every escalation
        # failed. Cleanup must still kill it and name the member it cannot.
        libproc = RefusingLibproc({3333: errno.EPERM})
        message = self.refusing_cleanup_error(libproc, lambda *_args: None)
        self.assertTrue(
            message.endswith(
                "; coalition vacancy check failed: coalition members survived "
                "bootout (1): pid 3333 '/fake/bin/member-3333' uid 0 ruid 0 svuid 0"
            ),
            message,
        )

    def test_contained_cleanup_accepts_bootout_that_kills_refusing_member(
        self,
    ) -> None:
        libproc = RefusingLibproc({3333: errno.EPERM})
        message = self.refusing_cleanup_error(
            libproc, lambda *_args: libproc.exited.add(3333)
        )
        self.assertNotIn("vacancy", message)
        self.assertTrue(
            message.endswith(refusal_detail(3333, signal.SIGKILL)), message
        )

    def test_vacated_instruments_roleaccount_refusals_are_pruned(self) -> None:
        dtsec = (
            "pid 13697 '/private/var/db/com.apple.xpc.roleaccountd.staging/"
            "exec/16777231.2194780.xpc/Contents/MacOS/"
            "com.apple.dt.instruments.dtsecurity' uid 0 ruid 0 svuid 0"
        )
        dtarb = (
            "pid 13676 '/private/var/db/com.apple.xpc.roleaccountd.staging/"
            "exec/16777231.2194759.xpc/Contents/MacOS/"
            "com.apple.dt.instruments.dtarbiter' uid 0 ruid 0 svuid 0"
        )
        hdr = "signaller uid 501 euid 501"
        refusals = [
            f"{sig} signal failed: identity-bound coalition signal failed: "
            f"{hdr}: {dtsec} refused {sig} with EPERM, {dtarb} refused {sig} with EPERM"
            for sig in ("SIGINFO", "SIGINT", "SIGTERM")
        ]
        drain = (
            f"coalition drain failed: coalition cleanup incomplete; "
            f"{hdr}: {dtsec} refused SIGKILL with EPERM"
        )
        self.assertEqual(run_xcode_tests.prune_vacated_instruments_refusals(refusals), [])
        self.assertEqual(
            run_xcode_tests.prune_vacated_instruments_refusals([*refusals, drain]), []
        )
        for kept in (
            [*refusals, drain, f"coalition vacancy check failed: coalition members survived bootout (1): {dtsec}"],
            [f"SIGINFO signal failed: identity-bound coalition signal failed: {hdr}: {dtsec} refused SIGINFO with EPERM, {refusal_detail(3333, signal.SIGINFO)}"],
            [f"SIGINFO signal failed: identity-bound coalition signal failed: {hdr}: {dtsec} refused SIGINFO with EPERM, 1 more"],
        ):
            self.assertEqual(run_xcode_tests.prune_vacated_instruments_refusals(kept), kept)

    def test_vacancy_check_waits_for_bootout_kills(self) -> None:
        libproc = RefusingLibproc({3333: errno.EPERM})
        census_calls = 0
        with refusing_coalition(libproc):
            census = run_xcode_tests.coalition_members

            def exit_on_third_census(
                coalition_id: int, deadline: float | None = None
            ) -> list[run_xcode_tests.ProcessIdentity]:
                nonlocal census_calls
                census_calls += 1
                if census_calls == 3:
                    libproc.exited.update({2222, 3333})
                return census(coalition_id, deadline)

            with mock.patch.object(
                run_xcode_tests, "coalition_members", exit_on_third_census
            ):
                run_xcode_tests.require_vacated_coalition(77, time.monotonic() + 2)
        self.assertEqual(census_calls, 3)

    def test_vacancy_check_names_survivors_after_wait(self) -> None:
        libproc = RefusingLibproc({3333: errno.EPERM})
        describe = run_xcode_tests.darwin_process_detail

        def exit_while_described(pid: int) -> str:
            detail = describe(pid)
            if pid == 2222:
                libproc.exited.add(pid)
            return detail

        started = time.monotonic()
        with refusing_coalition(libproc), mock.patch.object(
            run_xcode_tests, "darwin_process_detail", exit_while_described
        ), mock.patch.object(
            run_xcode_tests, "COALITION_VACANCY_WAIT_SECONDS", 0.05
        ), self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
            run_xcode_tests.require_vacated_coalition(77, started + 2)
        self.assertGreaterEqual(time.monotonic() - started, 0.05)
        self.assertEqual(
            str(raised.exception),
            "coalition members survived bootout (2): pid 3333 "
            "'/fake/bin/member-3333' uid 0 ruid 0 svuid 0, pid 2222 exited",
        )

    def vacancy_census_finalization(
        self, drain_error: Exception | None
    ) -> tuple[list[str], mock.Mock]:
        deadlines = run_xcode_tests.containment_cleanup_deadlines(
            time.monotonic() + 30
        )
        errors: list[str] = []
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "drain_coalition", side_effect=drain_error
            ), mock.patch.object(run_xcode_tests, "bootout_job"), mock.patch.object(
                run_xcode_tests, "confirm_job_absent"
            ), mock.patch.object(
                run_xcode_tests,
                "coalition_members",
                side_effect=run_xcode_tests.SimulatorLifecycleError(
                    "Darwin coalition census deadline expired"
                ),
            ) as census:
                run_xcode_tests.record_containment_finalization(
                    errors, job, 77, deadlines
                )
        return errors, census

    def test_clean_drain_skips_vacancy_census(self) -> None:
        # A census that fails after a clean drain and confirmed absence must
        # not turn a successful cleanup into a failure.
        errors, census = self.vacancy_census_finalization(None)
        self.assertEqual(errors, [])
        census.assert_not_called()

    def test_failed_drain_runs_vacancy_census(self) -> None:
        errors, census = self.vacancy_census_finalization(
            run_xcode_tests.SimulatorLifecycleError("coalition cleanup incomplete")
        )
        census.assert_called_once()
        self.assertEqual(
            errors,
            [
                "coalition drain failed: coalition cleanup incomplete",
                "coalition vacancy check failed: "
                "Darwin coalition census deadline expired",
            ],
        )

    def test_handshake_abort_drains_known_coalition_before_bootout(self) -> None:
        events: list[str] = []
        coalition_live = True

        def drain(*_args: object) -> None:
            nonlocal coalition_live
            events.append("drain")
            coalition_live = False

        def bootout(*_args: object) -> None:
            events.append("bootout")
            self.assertFalse(coalition_live)

        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "drain_coalition", side_effect=drain
            ), mock.patch.object(
                run_xcode_tests, "bootout_job", side_effect=bootout
            ), mock.patch.object(
                run_xcode_tests,
                "confirm_job_absent",
                side_effect=lambda *_args: events.append("confirm"),
            ):
                run_xcode_tests.abort_containment_handshake(job, 77, None)
        self.assertEqual(events, ["drain", "bootout", "confirm"])

    def test_drain_epsilon_preserves_finalization_across_cleanup_paths(self) -> None:
        for name, operation in self.containment_cleanup_operations():
            with self.subTest(path=name):
                self.assert_expired_drain_preserves_finalization(operation, False)

    def test_bootout_timeout_preserves_confirmation_across_cleanup_paths(self) -> None:
        for name, operation in self.containment_cleanup_operations():
            with self.subTest(path=name):
                self.assert_expired_drain_preserves_finalization(operation, True)

    def test_signal_exhaustion_preserves_finalization_across_cleanup_paths(self) -> None:
        for name, operation in self.containment_cleanup_operations():
            clock = [10.0]
            events: list[str] = []
            first_signal: list[str] = []

            def signal_members(
                _coalition_id: int, requested: signal.Signals, deadline: float
            ) -> None:
                events.append(requested.name)
                if first_signal:
                    return
                first_signal.append(requested.name)
                clock[0] = deadline + 0.000001
                raise run_xcode_tests.SimulatorLifecycleError("signal budget exhausted")

            def drain(_coalition_id: int, deadline: float) -> None:
                events.append("drain")
                if name == "handshake":
                    signal_members(77, signal.SIGKILL, deadline)
                raise run_xcode_tests.SimulatorLifecycleError("descendants remained")

            with self.subTest(path=name), tempfile.TemporaryDirectory() as directory:
                job = launchd_job(Path(directory))
                with mock.patch.object(
                    run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
                ), mock.patch.object(
                    run_xcode_tests, "cleanup_coalition_id", return_value=77
                ), mock.patch.object(
                    run_xcode_tests, "signal_coalition_members", side_effect=signal_members
                ), mock.patch.object(
                    run_xcode_tests, "pause_before_cleanup"
                ), mock.patch.object(
                    run_xcode_tests,
                    "drain_coalition",
                    side_effect=drain,
                ), mock.patch.object(
                    run_xcode_tests,
                    "bootout_job",
                    side_effect=recording_failure(events, "bootout", "bootout denied"),
                ), mock.patch.object(
                    run_xcode_tests,
                    "confirm_job_absent",
                    side_effect=recording_failure(events, "confirm", "absence denied"),
                ), mock.patch.object(
                    run_xcode_tests,
                    "require_vacated_coalition",
                    side_effect=recording_failure(events, "vacancy", "member survived"),
                ):
                    cleanup_error = self.cleanup_operation_result(operation, job)
            detail = cleanup_error or ""
            if name == "handshake":
                self.assertIn("coalition drain failed: signal budget exhausted", detail)
            else:
                self.assertIn(
                    f"{first_signal[0]} signal failed: signal budget exhausted", detail
                )
                self.assertIn("coalition drain failed: descendants remained", detail)
            self.assertIn("bootout failed: bootout denied", detail)
            self.assertIn("absence confirmation failed: absence denied", detail)
            self.assertIn("coalition vacancy check failed: member survived", detail)
            self.assertEqual(events[-3:], ["bootout", "confirm", "vacancy"])

    def test_lifecycle_cleanup_reserves_absence_confirmation_budget(self) -> None:
        deadlines: dict[str, object] = {}
        signal_deadlines: list[float] = []

        def capture(name: str) -> object:
            def operation(
                _value: object,
                deadline: float,
                process_cleanup_deadline: float | None = None,
            ) -> None:
                value: object = deadline
                if name == "bootout" and process_cleanup_deadline is not None:
                    value = (deadline, process_cleanup_deadline)
                deadlines[name] = value

            return operation

        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests.time, "monotonic", return_value=10.0
            ), mock.patch.object(
                run_xcode_tests, "cleanup_coalition_id", return_value=77
            ) as coalition, mock.patch.object(
                run_xcode_tests,
                "signal_coalition_members",
                side_effect=lambda _coalition, _signal, deadline: signal_deadlines.append(
                    deadline
                ),
            ), mock.patch.object(
                run_xcode_tests, "pause_before_cleanup"
            ), mock.patch.object(
                run_xcode_tests, "bootout_job", side_effect=capture("bootout")
            ), mock.patch.object(
                run_xcode_tests, "drain_coalition", side_effect=capture("drain")
            ), mock.patch.object(
                run_xcode_tests, "confirm_job_absent", side_effect=capture("confirm")
            ), forbid_coalition_census():
                self.assertIsNone(
                    run_xcode_tests.lifecycle_cleanup_error(job, None, False)
                )
        cleanup_by = 10.0 + run_xcode_tests.LIFECYCLE_CLEANUP_SECONDS
        teardown_by = cleanup_by - run_xcode_tests.CLEANUP_RESERVE_SECONDS
        cleanup_deadlines = run_xcode_tests.containment_cleanup_deadlines(
            cleanup_by, teardown_by
        )
        coalition.assert_called_once()
        coalition_deadlines = coalition.call_args.args[1]
        self.assertEqual(coalition.call_args.args[0], job)
        self.assertEqual(coalition_deadlines, cleanup_deadlines)
        self.assertEqual(
            deadlines,
            {
                "bootout": (
                    cleanup_by
                    - run_xcode_tests.CONTAINMENT_ABSENCE_RESERVE_SECONDS
                    - run_xcode_tests.CONTAINMENT_BOOTOUT_CLEANUP_RESERVE_SECONDS,
                    cleanup_by
                    - run_xcode_tests.CONTAINMENT_ABSENCE_RESERVE_SECONDS,
                ),
                "drain": cleanup_by
                - run_xcode_tests.CONTAINMENT_ABSENCE_RESERVE_SECONDS
                - run_xcode_tests.CONTAINMENT_BOOTOUT_CLEANUP_RESERVE_SECONDS
                - run_xcode_tests.CONTAINMENT_BOOTOUT_RESERVE_SECONDS,
                "confirm": cleanup_by,
            },
        )
        self.assertTrue(signal_deadlines)
        self.assertTrue(
            all(deadline == cleanup_deadlines.signal_by for deadline in signal_deadlines)
        )

    def test_bootstrap_timeout_always_aborts_possible_job(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            deadline = time.monotonic() + 1
            timeout = run_xcode_tests.SimulatorLifecycleError("launchctl timed out")
            with mock.patch.object(
                run_xcode_tests, "create_launchd_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "launchd_domain", return_value=f"gui/{os.getuid()}"
            ), mock.patch.object(
                run_xcode_tests, "launchctl_run", side_effect=timeout
            ) as launchctl, mock.patch.object(
                run_xcode_tests, "abort_containment_handshake"
            ) as abort:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "launchctl timed out"
                ):
                    run_xcode_tests.spawn_contained_job(["target"], False, deadline)
        bootstrap_deadline = launchctl.call_args.args[1]
        self.assertEqual(
            bootstrap_deadline,
            deadline - run_xcode_tests.CLEANUP_RESERVE_SECONDS,
        )
        self.assertEqual(launchctl.call_args.args[2], 2.0)
        abort.assert_called_once_with(
            job, None, deadline, run_xcode_tests.CLEANUP_RESERVE_SECONDS
        )

    def test_handshake_deadline_leaves_abort_reserve(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            deadline = 11.0
            started = subprocess.CompletedProcess([], 0, "", "")
            unavailable = run_xcode_tests.SimulatorLifecycleError("sidecar unavailable")
            with mock.patch.object(
                run_xcode_tests, "create_launchd_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "launchd_domain", return_value=f"gui/{os.getuid()}"
            ), mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=started
            ) as launchctl, mock.patch.object(
                run_xcode_tests.time, "monotonic", return_value=10.0
            ), mock.patch.object(
                run_xcode_tests,
                "wait_for_containment_sidecar",
                side_effect=unavailable,
            ) as handshake, mock.patch.object(
                run_xcode_tests, "abort_containment_handshake"
            ) as abort:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "sidecar unavailable"
                ):
                    run_xcode_tests.spawn_contained_job(
                        ["target"],
                        False,
                        deadline,
                        run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS,
                    )
        setup_deadline = deadline - run_xcode_tests.CLEANUP_RESERVE_SECONDS
        self.assertEqual(launchctl.call_args.args[1], setup_deadline)
        self.assertEqual(
            launchctl.call_args.args[2], run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS
        )
        handshake.assert_called_once_with(job, setup_deadline)
        abort.assert_called_once_with(
            job, None, deadline, run_xcode_tests.CLEANUP_RESERVE_SECONDS
        )

    def test_launchd_setup_preserves_primary_and_all_cleanup_failures(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory) / "job")
            job.root.mkdir()
            deadline = time.monotonic() + 60
            primary = run_xcode_tests.SimulatorLifecycleError("bootstrap failed")
            abort_error = run_xcode_tests.SimulatorLifecycleError("abort failed")
            # The failed abort makes cleanup boot the label out first; launchd
            # reports it absent, so the root removal is still attempted.
            with mock.patch.object(
                run_xcode_tests, "create_launchd_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "launchd_domain", return_value=f"gui/{os.getuid()}"
            ), mock.patch.object(
                run_xcode_tests, "launchctl_run", side_effect=[primary, LABEL_ABSENT]
            ), mock.patch.object(
                run_xcode_tests, "abort_containment_handshake", side_effect=abort_error
            ) as abort, mock.patch.object(
                run_xcode_tests.shutil, "rmtree", side_effect=OSError("root busy")
            ) as remove:
                with self.assertRaises(
                    run_xcode_tests.SimulatorLifecycleError
                ) as raised:
                    run_xcode_tests.spawn_contained_job(["target"], False, deadline)
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary), "bootstrap failed")
        self.assertIn(
            "launchd setup cleanup error: containment abort failed: abort failed; "
            "setup root removal failed: root busy",
            exception_evidence(primary),
        )
        abort.assert_called_once_with(
            job, None, deadline, run_xcode_tests.CLEANUP_RESERVE_SECONDS
        )
        remove.assert_called_once_with(job.root)

    def starved_setup_cleanup(
        self, launchctl: StarvedLaunchctl, deadline_offset: float
    ) -> tuple[BaseException, str, bool, bool, run_xcode_tests.LaunchdJob]:
        deadline = launchctl.clock + deadline_offset
        stderr = io.StringIO()
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory) / "job", None)
            job.root.mkdir()
            with mock.patch.object(
                run_xcode_tests, "create_launchd_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "launchd_domain", return_value=f"gui/{os.getuid()}"
            ), mock.patch.object(
                run_xcode_tests, "launchctl_run", side_effect=launchctl.run
            ), mock.patch.object(
                run_xcode_tests.time, "monotonic", side_effect=lambda: launchctl.clock
            ), mock.patch.object(
                run_xcode_tests.time, "sleep", side_effect=launchctl.sleep
            ), mock.patch.object(
                run_xcode_tests,
                "await_containment_handshake",
                side_effect=run_xcode_tests.SimulatorLifecycleError(
                    "containment handshake timeout"
                ),
            ), mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
                with self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
                    run_xcode_tests.spawn_contained_job(
                        ["target"],
                        False,
                        deadline,
                        cleanup_reserve=run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS,
                    )
            kept = job.root.exists(), (job.root / "job.plist").exists()
        return raised.exception, stderr.getvalue(), *kept, job

    def test_failed_setup_bootout_keeps_root_and_plist_for_its_label(self) -> None:
        # Hosted regression (R54-APB04): the abort's bootout timed out, the
        # root was removed and the still-loaded label was forgotten.
        launchctl = StarvedLaunchctl()
        error, stderr, root_kept, plist_kept, job = self.starved_setup_cleanup(
            launchctl, 600
        )
        self.assertEqual(str(error), "containment handshake timeout")
        self.assertTrue(root_kept)
        self.assertTrue(plist_kept)
        retained = f"launchd job retained: label={job.label} root={job.root}"
        self.assertIn(f"classification=containment-cleanup-failure; {retained}\n", stderr)
        evidence = exception_evidence(error)
        self.assertIn("containment abort failed: bootout failed: launchctl timed out", evidence)
        self.assertIn(f"label bootout failed: launchctl timed out; {retained}", evidence)
        self.assertNotIn("setup root removal failed", evidence)
        started, retry_by = launchctl.label_calls[0]
        self.assertEqual(
            retry_by, started + run_xcode_tests.CONTAINMENT_LABEL_BOOTOUT_SECONDS
        )
        self.assertGreater(len(launchctl.label_calls), 1)

    def test_label_bootout_retry_stays_inside_cleanup_deadline(self) -> None:
        # The starved abort leaves the label bootout less than its own budget
        # before the caller's deadline, so the deadline must bound the retry.
        launchctl = StarvedLaunchctl()
        deadline = launchctl.clock + 50
        error, _stderr, root_kept, _plist_kept, _job = self.starved_setup_cleanup(
            launchctl, 50
        )
        self.assertTrue(root_kept)
        self.assertIn("label bootout failed", exception_evidence(error))
        started, _ = launchctl.label_calls[0]
        self.assertGreater(
            started + run_xcode_tests.CONTAINMENT_LABEL_BOOTOUT_SECONDS, deadline
        )
        self.assertEqual({retry_by for _, retry_by in launchctl.label_calls}, {deadline})
        self.assertLessEqual(launchctl.clock, deadline)
        # Every label call gets the full bootout budget; only the last one may
        # be cut to what is left before the deadline.
        *full, last = launchctl.label_maximums
        self.assertGreater(len(full), 0)
        self.assertEqual(full, [run_xcode_tests.LAUNCHCTL_BOOTOUT_SECONDS] * len(full))
        last_started, _ = launchctl.label_calls[-1]
        self.assertEqual(
            last,
            min(
                run_xcode_tests.LAUNCHCTL_BOOTOUT_SECONDS,
                deadline
                - run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
                - last_started,
            ),
        )

    def test_label_bootout_releases_setup_root(self) -> None:
        for answers in (
            (subprocess.CompletedProcess([], 0, "", ""),),
            (LABEL_ABSENT,),
            (LABEL_BOOTOUT_TIMEOUT, LABEL_ABSENT),
        ):
            with self.subTest(answers=answers):
                launchctl = StarvedLaunchctl(label_bootouts=answers)
                error, stderr, root_kept, _plist_kept, _job = self.starved_setup_cleanup(
                    launchctl, 600
                )
                self.assertFalse(root_kept)
                self.assertEqual(stderr, "")
                evidence = exception_evidence(error)
                self.assertIn("containment abort failed", evidence)
                self.assertNotIn("label bootout failed", evidence)
                self.assertNotIn("retained", evidence)
                self.assertEqual(len(launchctl.label_calls), len(answers))

    def test_clean_setup_abort_skips_label_bootout(self) -> None:
        launchctl = StarvedLaunchctl(
            plist_bootout=subprocess.CompletedProcess([], 0, "", "")
        )
        error, stderr, root_kept, _plist_kept, _job = self.starved_setup_cleanup(
            launchctl, 600
        )
        self.assertFalse(root_kept)
        self.assertEqual(stderr, "")
        self.assertEqual(exception_evidence(error), "containment handshake timeout")
        self.assertEqual(launchctl.label_calls, [])

    def test_label_bootout_refuses_foreign_service(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = replace(
                launchd_job(Path(directory)),
                service=f"gui/{os.getuid()}/com.example.other",
            )
            with mock.patch.object(run_xcode_tests, "launchctl_retry") as launchctl:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "invalid launchd containment service",
                ):
                    run_xcode_tests.bootout_job_label(job, None)
        launchctl.assert_not_called()

    def test_attempt_observation_reserves_evidence_and_cleanup_time(self) -> None:
        args = argparse.Namespace(wall_deadline=100.0, wall_timeout=100, idle_timeout=300)
        job = launchd_job(Path("/tmp/unused-job"))
        with mock.patch.object(
            run_xcode_tests, "read_job_bytes", return_value=(b"", 0)
        ) as read, mock.patch.object(
            run_xcode_tests, "job_status", return_value=None
        ) as status, mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=[0.0, 99.25]
        ), mock.patch.object(run_xcode_tests.time, "sleep"):
            result = run_xcode_tests.observe_attempt(job, args, 0.0, io.StringIO(), [])
        self.assertEqual(result, (None, "", "wall-timeout=100s"))
        read.assert_not_called()
        status.assert_not_called()

    def test_attempt_observation_stops_when_status_read_hits_deadline(self) -> None:
        args = argparse.Namespace(wall_deadline=100.0, wall_timeout=100, idle_timeout=300)
        job = launchd_job(Path("/tmp/unused-job"))
        with mock.patch.object(
            run_xcode_tests, "read_job_bytes"
        ) as read, mock.patch.object(
            run_xcode_tests,
            "job_status",
            side_effect=run_xcode_tests.OperationDeadlineExpired("status stalled"),
        ), mock.patch.object(
            run_xcode_tests.time, "monotonic", return_value=0.0
        ):
            result = run_xcode_tests.observe_attempt(job, args, 0.0, io.StringIO(), [])
        self.assertEqual(result, (None, "", "wall-timeout=100s"))
        read.assert_not_called()

    def test_attempt_output_read_is_chunk_bounded(self) -> None:
        payload = b"x" * (run_xcode_tests.ATTEMPT_OUTPUT_CHUNK_BYTES + 1)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "stdout.log"
            path.write_bytes(payload)
            first, offset = run_xcode_tests.read_job_bytes(path, 0)
            second, final_offset = run_xcode_tests.read_job_bytes(path, offset)
        self.assertEqual(len(first), run_xcode_tests.ATTEMPT_OUTPUT_CHUNK_BYTES)
        self.assertEqual(second, b"x")
        self.assertEqual(final_offset, len(payload))

    def test_attempt_output_read_has_hard_deadline(self) -> None:
        entered = threading.Event()
        release = threading.Event()

        def stalled_read(_path: Path, _offset: int) -> tuple[bytes, int]:
            entered.set()
            release.wait(1)
            return b"late", 4

        started = time.monotonic()
        try:
            with mock.patch.object(
                run_xcode_tests, "read_job_bytes_now", side_effect=stalled_read
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.OperationDeadlineExpired,
                    "output read deadline expired",
                ):
                    run_xcode_tests.read_job_bytes(
                        Path("/tmp/unused-output"), 0, started + 0.02
                    )
            self.assertTrue(entered.is_set())
            self.assertLess(time.monotonic() - started, 0.2)
        finally:
            release.set()

    def test_completed_attempt_drains_all_bounded_output_chunks(self) -> None:
        prefix = b"x" * run_xcode_tests.ATTEMPT_OUTPUT_CHUNK_BYTES
        args = argparse.Namespace(wall_deadline=100.0, wall_timeout=100, idle_timeout=300)
        job = launchd_job(Path("/tmp/unused-job"))
        log = io.StringIO()
        stdout = io.StringIO()
        with mock.patch.object(
            run_xcode_tests, "read_job_bytes", side_effect=[(prefix, len(prefix)), (b"tail", len(prefix) + 4)]
        ) as read, mock.patch.object(
            run_xcode_tests, "job_status", return_value=0
        ), mock.patch.object(
            run_xcode_tests.time, "monotonic", return_value=0.0
        ), mock.patch.object(
            run_xcode_tests.time, "sleep"
        ), mock.patch.object(run_xcode_tests.sys, "stdout", stdout):
            result = run_xcode_tests.observe_attempt(job, args, 0.0, log, [])
        expected = prefix.decode() + "tail"
        self.assertEqual(result, (0, expected, None))
        self.assertEqual(log.getvalue(), expected)
        self.assertEqual(stdout.getvalue(), expected)
        self.assertEqual(read.call_count, 2)

    def test_attempt_output_stops_before_expired_writes(self) -> None:
        log = mock.Mock()
        stdout = mock.Mock()
        with mock.patch.object(
            run_xcode_tests.time, "monotonic", side_effect=[99.0, 99.25]
        ), mock.patch.object(run_xcode_tests.sys, "stdout", stdout):
            published = run_xcode_tests.publish_attempt_output(
                "late output", log, [], 99.25
            )
        self.assertFalse(published)
        log.write.assert_not_called()
        stdout.write.assert_not_called()
        stdout.flush.assert_not_called()

    def test_attempt_output_write_has_hard_deadline(self) -> None:
        entered = threading.Event()
        release = threading.Event()
        log = mock.Mock()
        stdout = mock.Mock()

        def stalled_write(_content: str) -> None:
            entered.set()
            release.wait(1)

        log.write.side_effect = stalled_write
        started = time.monotonic()
        try:
            with mock.patch.object(run_xcode_tests.sys, "stdout", stdout):
                published = run_xcode_tests.publish_attempt_output(
                    "blocked output", log, [], started + 0.02
                )
            self.assertFalse(published)
            self.assertTrue(entered.is_set())
            self.assertLess(time.monotonic() - started, 0.2)
            stdout.write.assert_not_called()
        finally:
            release.set()

    def test_attempt_stdout_write_has_hard_deadline(self) -> None:
        entered = threading.Event()
        release = threading.Event()
        stdout = mock.Mock()

        def stalled_write(_content: str) -> None:
            entered.set()
            release.wait(1)

        stdout.write.side_effect = stalled_write
        started = time.monotonic()
        try:
            with mock.patch.object(run_xcode_tests.sys, "stdout", stdout):
                published = run_xcode_tests.publish_attempt_output(
                    "blocked output", io.StringIO(), [], started + 0.02
                )
            self.assertFalse(published)
            self.assertTrue(entered.is_set())
            self.assertLess(time.monotonic() - started, 0.2)
            stdout.flush.assert_not_called()
        finally:
            release.set()

    def test_process_evidence_deadline_precedes_cleanup_reserve(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            execution_budget = 4.0
            args.wall_deadline = (
                90.0
                + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
                + execution_budget
            )
            job = launchd_job(root / "job")
            job.root.mkdir()
            with mock.patch.object(
                run_xcode_tests,
                "remaining_wall_budget",
                return_value=(
                    run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
                    + execution_budget
                ),
            ), mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "observe_attempt", return_value=(None, "", "idle-timeout=300s")
            ), mock.patch.object(
                run_xcode_tests.time, "monotonic", return_value=90.0
            ), mock.patch.object(
                run_xcode_tests, "launchd_job_evidence", return_value="evidence"
            ) as evidence, mock.patch.object(
                run_xcode_tests, "cleanup_contained_job"
            ) as cleanup, mock.patch.object(run_xcode_tests, "job_output") as final_output:
                run_xcode_tests.run_attempt(args, args.command, io.StringIO(), 1, 0.0, [])
        evidence_deadline = evidence.call_args.args[1]
        self.assertEqual(evidence_deadline, 90.25)
        self.assertLessEqual(
            evidence_deadline,
            args.wall_deadline - run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS,
        )
        cleanup.assert_called_once_with(job, args.wall_deadline, True)
        final_output.assert_not_called()

    def test_attempt_cleanup_failure_preserves_exit_without_duplicate_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.wall_deadline = (
                time.monotonic()
                + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
                + 4
            )
            job = launchd_job(root / "job")
            job.root.mkdir()
            cleanup_error = run_xcode_tests.SimulatorLifecycleError(
                "launchctl timed out"
            )
            # The cleanup error makes the attempt boot the label out before it
            # removes the root; launchd confirms the label is gone.
            with mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "observe_attempt", return_value=(65, "failed", None)
            ), mock.patch.object(
                run_xcode_tests, "cleanup_contained_job", side_effect=cleanup_error
            ) as cleanup, mock.patch.object(
                run_xcode_tests, "bootout_job_label"
            ) as label:
                outcome = run_xcode_tests.run_attempt(
                    args, args.command, io.StringIO(), 1, 0.0, []
                )
        self.assertEqual(outcome.returncode, 65)
        self.assertEqual(outcome.cleanup_error, "launchctl timed out")
        self.assertIn("containment cleanup error = launchctl timed out", outcome.process_evidence)
        cleanup.assert_called_once_with(job, args.wall_deadline, False)
        label.assert_called_once_with(job, args.wall_deadline)
        self.assertFalse(job.root.exists())

    def retained_root_sites(
        self, job: run_xcode_tests.LaunchdJob, args: argparse.Namespace
    ) -> dict[str, tuple[dict[str, object], Callable[[], object], float | None, int]]:
        primary = run_xcode_tests.SimulatorLifecycleError("primary failure")
        cleanup = "bootout failed: launchctl timed out"

        def lifecycle(**status: object) -> dict[str, object]:
            return {
                "wait_for_job_status": mock.Mock(**status),
                "lifecycle_cleanup_error": mock.Mock(return_value=cleanup),
            }

        def run_lifecycle() -> object:
            return run_xcode_tests.contained_lifecycle_process(["target"], 1, None)

        return {
            "lifecycle": (lifecycle(return_value=0), run_lifecycle, None, 1),
            "lifecycle-failure": (lifecycle(side_effect=primary), run_lifecycle, None, 1),
            **self.retained_root_attempt_sites(args, primary, cleanup),
        }

    def retained_root_attempt_sites(
        self,
        args: argparse.Namespace,
        primary: run_xcode_tests.SimulatorLifecycleError,
        cleanup: str,
    ) -> dict[str, tuple[dict[str, object], Callable[[], object], float | None, int]]:
        def attempt(**observed: object) -> dict[str, object]:
            return {
                "observe_attempt": mock.Mock(**observed),
                "cleanup_contained_job": mock.Mock(
                    side_effect=run_xcode_tests.SimulatorLifecycleError(cleanup)
                ),
            }

        def run_attempt() -> object:
            return run_xcode_tests.run_attempt(
                args, args.command, io.StringIO(), 1, 0.0, []
            )

        failed = {"return_value": (65, "failed", None)}
        # An interrupt after the attempt's own cleanup reaches the failed
        # attempt path, which must keep the root that cleanup kept.
        interrupted = {
            **attempt(**failed),
            "cleanup_process_evidence": mock.Mock(side_effect=KeyboardInterrupt),
        }
        # Acceptance probe lk1: an interrupt in the first signal pause of the
        # attempt's own cleanup, before its plist bootout.
        cut_short = {
            "observe_attempt": mock.Mock(**failed),
            "signal_coalition_members": mock.Mock(),
            "pause_before_cleanup": mock.Mock(side_effect=KeyboardInterrupt),
        }
        deadline = args.wall_deadline
        return {
            "attempt": (attempt(**failed), run_attempt, deadline, 1),
            "attempt-failure": (attempt(side_effect=primary), run_attempt, deadline, 1),
            "attempt-interrupted": (interrupted, run_attempt, deadline, 2),
            "attempt-cleanup-interrupted": (cut_short, run_attempt, deadline, 1),
        }

    def test_contained_cleanup_sites_keep_root_when_label_bootout_fails(self) -> None:
        sites = (
            "lifecycle",
            "lifecycle-failure",
            "attempt",
            "attempt-failure",
            "attempt-interrupted",
            "attempt-cleanup-interrupted",
        )
        for name in sites:
            with self.subTest(site=name), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                args = simulator_args(root)
                args.wall_deadline = time.monotonic() + 600
                job = launchd_job(root / "job")
                job.root.mkdir()
                (job.root / "job.plist").write_bytes(b"plist")
                patches, site, deadline, bootouts = self.retained_root_sites(job, args)[name]
                stderr = io.StringIO()
                with mock.patch.multiple(
                    run_xcode_tests, spawn_contained_job=mock.Mock(return_value=job), **patches
                ), mock.patch.object(
                    run_xcode_tests,
                    "bootout_job_label",
                    side_effect=run_xcode_tests.SimulatorLifecycleError("launchctl timed out"),
                ) as label, mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
                    try:
                        result = site()
                    except BaseException as error:
                        result = error
                self.assertTrue((job.root / "job.plist").exists())
                retained = f"launchd job retained: label={job.label} root={job.root}"
                self.assertIn(retained, stderr.getvalue())
                detail = (
                    result.cleanup_error
                    if isinstance(result, run_xcode_tests.AttemptOutcome)
                    else exception_evidence(result)
                )
                self.assertIn(retained, detail)
                self.assertEqual(label.call_args_list, [mock.call(job, deadline)] * bootouts)

    def test_interrupted_attempt_cleanup_boots_label_out_before_root_removal(self) -> None:
        # Acceptance probe lk1 (R54-APB04 F1): an interrupt in the attempt's
        # own cleanup, before its plist bootout, removed the root without a
        # label bootout, so the label stayed loaded with no record left.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.wall_deadline = time.monotonic() + 600
            job = launchd_job(root / "job")
            job.root.mkdir()
            interrupt = KeyboardInterrupt()
            with mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "observe_attempt", return_value=(0, "ok", None)
            ), mock.patch.object(
                run_xcode_tests, "signal_coalition_members"
            ), mock.patch.object(
                run_xcode_tests, "pause_before_cleanup", side_effect=interrupt
            ), mock.patch.object(
                run_xcode_tests, "bootout_job"
            ) as plist_bootout, mock.patch.object(
                run_xcode_tests, "bootout_job_label"
            ) as label:
                with self.assertRaises(KeyboardInterrupt) as raised:
                    run_xcode_tests.run_attempt(
                        args, args.command, io.StringIO(), 1, 0.0, []
                    )
            root_kept = job.root.exists()
        self.assertIs(raised.exception, interrupt)
        plist_bootout.assert_not_called()
        label.assert_called_once_with(job, args.wall_deadline)
        self.assertFalse(root_kept)
        self.assertIn(
            "xcodebuild cleanup error: containment cleanup interrupted: "
            "KeyboardInterrupt raised without safe detail",
            exception_evidence(raised.exception),
        )

    def test_attempt_status_error_survives_failed_containment_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.wall_deadline = (
                time.monotonic()
                + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
                + 4
            )
            job = launchd_job(root / "job")
            job.root.mkdir()
            primary = run_xcode_tests.SimulatorLifecycleError("invalid xcodebuild status")
            cleanup_error = run_xcode_tests.SimulatorLifecycleError("containment stuck")
            with mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "observe_attempt", side_effect=primary
            ), mock.patch.object(
                run_xcode_tests, "cleanup_contained_job", side_effect=cleanup_error
            ) as cleanup, mock.patch.object(
                run_xcode_tests, "bootout_job_label"
            ) as label:
                with self.assertRaises(
                    run_xcode_tests.SimulatorLifecycleError
                ) as raised:
                    run_xcode_tests.run_attempt(
                        args, args.command, io.StringIO(), 1, 0.0, []
                    )
            self.assertFalse(job.root.exists())
        self.assertIs(raised.exception, primary)
        self.assertEqual(str(primary), "invalid xcodebuild status")
        self.assertIn(
            "xcodebuild cleanup error: containment cleanup failed: containment stuck",
            exception_evidence(primary),
        )
        cleanup.assert_called_once_with(job, args.wall_deadline, True)
        label.assert_called_once_with(job, args.wall_deadline)

    def test_run_attempt_keeps_xcodebuild_launchd_contained(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            args = simulator_args(Path(directory))
            args.wall_deadline = (
                time.monotonic()
                + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
                + 4
            )
            job = launchd_job(Path(directory) / "job")
            job.root.mkdir()
            with mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ) as contained, mock.patch.object(
                run_xcode_tests, "spawn_direct_job"
            ) as direct, mock.patch.object(
                run_xcode_tests, "observe_attempt", return_value=(0, "passed", None)
            ), mock.patch.object(run_xcode_tests, "cleanup_contained_job"):
                outcome = run_xcode_tests.run_attempt(
                    args, args.command, io.StringIO(), 1, 0.0, []
                )
        self.assertEqual(outcome.returncode, 0)
        contained.assert_called_once_with(
            args.command,
            True,
            args.wall_deadline - run_xcode_tests.TIMEOUT_EVIDENCE_SECONDS,
            bootstrap_maximum=run_xcode_tests.LIFECYCLE_BOOTSTRAP_SECONDS,
            cleanup_reserve=run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS,
        )
        direct.assert_not_called()

    def test_delayed_setup_cannot_cross_cutoff_or_consume_reserves(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            clock = [0.0]
            wall_deadline = HOSTED_ATTEMPT_WALL_TIMEOUT
            launch_deadline = wall_deadline - 0.25
            setup_cutoff = launch_deadline - 15.5
            started = subprocess.CompletedProcess([], 0, "", "")
            def delayed_acknowledgement(
                _job: run_xcode_tests.LaunchdJob,
                _token: str,
                _coalition_id: int,
                deadline: float | None,
            ) -> None:
                assert deadline is not None
                self.assertEqual(deadline, setup_cutoff)
                clock[0] = deadline + 0.01
            with mock.patch.object(
                run_xcode_tests, "create_launchd_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests, "launchd_domain", return_value=f"gui/{os.getuid()}"
            ), mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=started
            ), mock.patch.object(
                run_xcode_tests,
                "await_containment_handshake",
                return_value=({}, 77, mock.sentinel.wrapper),
            ), mock.patch.object(
                run_xcode_tests, "validate_containment_sidecar"
            ), mock.patch.object(
                run_xcode_tests,
                "write_containment_acknowledgement",
                side_effect=delayed_acknowledgement,
            ), mock.patch.object(
                run_xcode_tests.time, "monotonic", side_effect=lambda: clock[0]
            ), mock.patch.object(
                run_xcode_tests, "abort_containment_handshake"
            ) as abort:
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "containment setup deadline expired",
                ):
                    run_xcode_tests.spawn_contained_job(
                        ["target"], False, launch_deadline, 10.0, 15.5
                    )
        self.assertEqual(launch_deadline - setup_cutoff, 15.5)
        self.assertEqual(wall_deadline - launch_deadline, 0.25)
        abort.assert_called_once_with(
            job, 77, launch_deadline, 15.5
        )

    def test_runner_fails_closed_only_for_successful_cleanup_error(self) -> None:
        for expected in (0, 7, 65, 124, 125):
            with self.subTest(returncode=expected), tempfile.TemporaryDirectory() as directory:
                args = simulator_args(Path(directory))
                args.command = ["fake-xcodebuild"]
                args.simulator_name = None
                outcome = run_xcode_tests.AttemptOutcome(
                    expected, "target output", None, "", "launchctl timed out"
                )
                stderr = io.StringIO()
                with mock.patch.object(
                    run_xcode_tests, "run_attempt", return_value=outcome
                ) as attempt, mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
                    actual = run_xcode_tests.run(args)
            required = (
                run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
                if expected == 0
                else expected
            )
            self.assertEqual(actual, required)
            self.assertIn("classification=containment-cleanup-failure", stderr.getvalue())
            attempt.assert_called_once()

    def test_evidence_failure_keeps_cleanup_classification_visible(self) -> None:
        # Exit 126 wins when the log failed too, but the cleanup failure must
        # still print its classification (R54-APB04).
        for returncode in (0, 65):
            with self.subTest(returncode=returncode), tempfile.TemporaryDirectory() as directory:
                args = simulator_args(Path(directory))
                args.command = ["fake-xcodebuild"]
                args.simulator_name = None
                outcome = run_xcode_tests.AttemptOutcome(
                    returncode, "target output", None, "", "launchctl timed out"
                )

                def failed_log(
                    *arguments: object,
                ) -> run_xcode_tests.AttemptOutcome:
                    evidence_errors = arguments[5]
                    assert isinstance(evidence_errors, list)
                    evidence_errors.append(OSError("log volume full"))
                    return outcome

                stderr = io.StringIO()
                with mock.patch.object(
                    run_xcode_tests, "run_attempt", side_effect=failed_log
                ), mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
                    actual = run_xcode_tests.run(args)
            self.assertEqual(actual, run_xcode_tests.EVIDENCE_FAILURE)
            lines = stderr.getvalue().splitlines()
            self.assertIn(
                "classification=containment-cleanup-failure; launchctl timed out", lines
            )
            self.assertIn("classification=evidence-write-failure; log volume full", lines)

    def test_timeout_evidence_failure_keeps_timeout_and_cleanup_lines(self) -> None:
        # Acceptance probe x1 (R54-APB04 F2): a failed timeout-evidence write
        # returned 126 before the timeout and cleanup classifications printed.
        with tempfile.TemporaryDirectory() as directory:
            args = simulator_args(Path(directory))
            args.command = ["fake-xcodebuild"]
            args.simulator_name = None
            outcome = run_xcode_tests.AttemptOutcome(
                -signal.SIGKILL,
                "Test Case 'example' started\n",
                "wall-timeout=1800s",
                "",
                "launchctl timed out",
            )
            stderr = io.StringIO()
            with mock.patch.object(
                run_xcode_tests, "run_attempt", return_value=outcome
            ) as attempt, mock.patch.object(
                run_xcode_tests,
                "write_timeout_evidence",
                side_effect=OSError("diagnostics volume full"),
            ), mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
                actual = run_xcode_tests.run(args)
        self.assertEqual(actual, run_xcode_tests.EVIDENCE_FAILURE)
        attempt.assert_called_once()
        self.assertEqual(
            stderr.getvalue().splitlines(),
            [
                "classification=test-execution-timeout; wall-timeout=1800s",
                "classification=containment-cleanup-failure; launchctl timed out",
                "classification=evidence-write-failure; diagnostics volume full",
            ],
        )

    def test_timeout_classification_survives_cleanup_failure(self) -> None:
        completed = (
            "Test Suite 'PomodoroughUITests.xctest' passed\n"
            "Test Suite 'All tests' passed\n"
            " Executed 1 tests, with 0 failures\n"
        )
        for output, expected in (
            (completed, run_xcode_tests.POST_TEST_TIMEOUT),
            ("Test Case 'example' started\n", run_xcode_tests.TEST_EXECUTION_TIMEOUT),
        ):
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as directory:
                args = simulator_args(Path(directory))
                args.command = ["fake-xcodebuild"]
                args.simulator_name = None
                outcome = run_xcode_tests.AttemptOutcome(
                    -signal.SIGKILL,
                    output,
                    "wall-timeout=1800s",
                    run_xcode_tests.cleanup_process_evidence(
                        "process evidence\n", "launchctl timed out"
                    ),
                    "launchctl timed out",
                )
                granted: list[float] = []
                stderr = io.StringIO()
                with mock.patch.object(
                    run_xcode_tests, "run_attempt", return_value=outcome
                ), mock.patch.object(
                    run_xcode_tests.subprocess,
                    "Popen",
                    side_effect=slow_evidence_writer_popen(granted),
                ), mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
                    actual = run_xcode_tests.run(args)
                evidence = {
                    path.name: path.read_text(encoding="utf-8")
                    for path in args.diagnostics_dir.glob("*timeout.txt")
                }
            self.assertEqual(actual, expected)
            self.assertEqual(len(granted), 2)
            self.assert_timeout_cleanup_failure_evidence(evidence, stderr)

    def assert_timeout_cleanup_failure_evidence(
        self, evidence: dict[str, str], stderr: io.StringIO
    ) -> None:
        self.assertEqual(set(evidence), {"attempt-1-timeout.txt", "timeout.txt"})
        self.assertTrue(
            all(
                "containment cleanup error = launchctl timed out" in value
                for value in evidence.values()
            )
        )
        self.assertIn("classification=containment-cleanup-failure", stderr.getvalue())

    def test_sigterm_request_raises_only_once(self) -> None:
        with fresh_termination() as state:
            with self.assertRaises(run_xcode_tests.RunnerTerminated) as raised:
                run_xcode_tests.request_termination(signal.SIGTERM, None)
            # A repeat while the first request unwinds is only recorded.
            run_xcode_tests.request_termination(signal.SIGTERM, None)
        self.assertEqual(raised.exception.signal_number, signal.SIGTERM)
        self.assertEqual(state.signal_number, signal.SIGTERM)

    def test_sigterm_during_cleanup_raises_after_outermost_cleanup(self) -> None:
        steps: list[str] = []
        with fresh_termination():
            with self.assertRaises(run_xcode_tests.RunnerTerminated):
                with run_xcode_tests.TerminationDeferred():
                    with run_xcode_tests.TerminationDeferred():
                        run_xcode_tests.request_termination(signal.SIGTERM, None)
                        steps.append("inner")
                    steps.append("outer")
        self.assertEqual(steps, ["inner", "outer"])

    def test_cleanup_error_is_not_replaced_by_deferred_sigterm(self) -> None:
        cleanup_error = RuntimeError("cleanup failed")
        with fresh_termination():
            with self.assertRaises(RuntimeError) as raised:
                with run_xcode_tests.TerminationDeferred():
                    run_xcode_tests.request_termination(signal.SIGTERM, None)
                    raise cleanup_error
            # The request stays pending for the next check outside cleanup.
            with self.assertRaises(run_xcode_tests.RunnerTerminated):
                run_xcode_tests.raise_requested_termination()
        self.assertIs(raised.exception, cleanup_error)

    def test_cleanup_for_a_handled_sigterm_does_not_raise_it_again(self) -> None:
        steps: list[str] = []
        with fresh_termination():
            try:
                run_xcode_tests.request_termination(signal.SIGTERM, None)
            except run_xcode_tests.RunnerTerminated:
                with run_xcode_tests.TerminationDeferred():
                    steps.append("cleanup")
                steps.append("after cleanup")
        self.assertEqual(steps, ["cleanup", "after cleanup"])

    def test_no_contained_job_is_created_after_sigterm(self) -> None:
        state = run_xcode_tests.TerminationState(signal_number=signal.SIGTERM)
        with mock.patch.object(run_xcode_tests, "TERMINATION", state), mock.patch.object(
            run_xcode_tests.tempfile, "mkdtemp"
        ) as mkdtemp:
            with self.assertRaises(run_xcode_tests.RunnerTerminated):
                run_xcode_tests.create_launchd_job()
        mkdtemp.assert_not_called()

    def runner_roots_after(self, operation: Callable[[], object]) -> list[str]:
        # Runs job creation under a private TMPDIR without reaching launchctl,
        # and lists the runner roots it left there.
        with tempfile.TemporaryDirectory() as directory, mock.patch.object(
            run_xcode_tests.tempfile, "tempdir", directory
        ), mock.patch.object(
            run_xcode_tests, "launchd_domain", return_value=f"gui/{os.getuid()}"
        ), mock.patch.object(
            run_xcode_tests, "launchctl_run", side_effect=AssertionError("launchctl reached")
        ):
            operation()
            return sorted(path.name for path in Path(directory).glob("pomodorough-xcode-*"))

    def test_sigterm_while_building_job_record_leaves_no_job_root(self) -> None:
        # R54-APB07: a SIGTERM handled after mkdtemp, while the job record was
        # built, used to leave the new root behind.
        record = run_xcode_tests.LaunchdJob

        def terminating_record(*fields: object) -> run_xcode_tests.LaunchdJob:
            run_xcode_tests.request_termination(signal.SIGTERM, None)
            return record(*fields)

        def create() -> None:
            with self.assertRaises(run_xcode_tests.RunnerTerminated):
                run_xcode_tests.create_launchd_job()

        with fresh_termination(), mock.patch.object(
            run_xcode_tests, "LaunchdJob", terminating_record
        ):
            self.assertEqual(self.runner_roots_after(create), [])

    def test_interrupt_after_job_root_exists_leaves_no_job_root(self) -> None:
        create = run_xcode_tests.create_launchd_job
        instructions = list(dis.get_instructions(create))
        mkdtemp = next(
            index for index, instruction in enumerate(instructions)
            if instruction.argval == "mkdtemp"
        )
        created = next(
            instruction.offset
            for instruction in instructions[mkdtemp:]
            if instruction.opname.startswith("STORE_")
        )
        traced: list[int] = []
        self.runner_roots_after(
            lambda: traced.extend(traced_opcode_offsets(create, create)[0])
        )
        # A NOP or the return cannot run a signal handler. Raising at every
        # other opcode covers each point where SIGTERM or Ctrl-C can reach
        # Python once the root exists, and more.
        inert = {
            instruction.offset
            for instruction in instructions
            if instruction.opname in {"NOP", "RETURN_VALUE"}
        }
        window = [offset for offset in traced if offset > created and offset not in inert]
        self.assertGreater(len(window), 10, window)
        for offset in window:
            with self.subTest(offset=offset):
                roots = self.runner_roots_after(
                    lambda: interrupt_at_opcode(create, offset, create, f"creation at {offset}")
                )
                self.assertEqual(roots, [])

    def test_interrupt_right_after_job_creation_reaches_setup_cleanup(self) -> None:
        spawn = run_xcode_tests.spawn_contained_job
        instructions = list(dis.get_instructions(spawn))
        stored = opcode_after_store(spawn, "job")
        offset = next(
            instruction.offset
            for instruction in instructions
            if instruction.offset >= stored and instruction.opname != "NOP"
        )
        roots = self.runner_roots_after(
            lambda: interrupt_at_opcode(
                spawn,
                offset,
                lambda: spawn(["/usr/bin/true"], True, None),
                "interrupted after job creation",
            )
        )
        self.assertEqual(roots, [])

    def test_sigterm_during_job_root_removal_waits_for_removal(self) -> None:
        remove = run_xcode_tests.remove_job_root

        def terminating_removal(root: Path) -> None:
            run_xcode_tests.request_termination(signal.SIGTERM, None)
            remove(root)

        interrupt = KeyboardInterrupt("record interrupted")
        escaped: list[BaseException] = []

        def create() -> None:
            try:
                run_xcode_tests.create_launchd_job()
            except BaseException as error:
                escaped.append(error)

        with fresh_termination(), mock.patch.multiple(
            run_xcode_tests,
            LaunchdJob=mock.Mock(side_effect=interrupt),
            remove_job_root=terminating_removal,
        ):
            self.assertEqual(self.runner_roots_after(create), [])
        self.assertEqual([type(error) for error in escaped], [run_xcode_tests.RunnerTerminated])
        self.assertIs(escaped[0].__context__, interrupt)

    def test_job_record_failure_reports_job_root_removal_failure(self) -> None:
        # The error that stopped the job record keeps the removal failure, so
        # a root left behind is reported (R54-APB07, acceptance mutant J4).
        interrupt = KeyboardInterrupt("record interrupted")
        with mock.patch.multiple(
            run_xcode_tests,
            LaunchdJob=mock.Mock(side_effect=interrupt),
            remove_job_root=mock.Mock(side_effect=OSError("forced root removal failure")),
        ), self.assertRaises(KeyboardInterrupt) as raised:
            self.runner_roots_after(run_xcode_tests.create_launchd_job)
        self.assertIs(raised.exception, interrupt)
        self.assertEqual(
            raised.exception.__notes__,
            [
                "launchd setup cleanup error: setup root removal failed: "
                "forced root removal failure"
            ],
        )

    def signalled_job_record_error(
        self, signal_number: signal.Signals, handler: Callable[..., object]
    ) -> BaseException:
        # Delivers a real signal to the installed handler while the job record
        # is built, with the root removal failing, and returns what escaped.
        record = run_xcode_tests.LaunchdJob

        def signalled_record(*fields: object) -> run_xcode_tests.LaunchdJob:
            signal.raise_signal(signal_number)
            return record(*fields)

        previous = signal.signal(signal_number, handler)
        self.addCleanup(signal.signal, signal_number, previous)
        with fresh_termination(), mock.patch.multiple(
            run_xcode_tests,
            LaunchdJob=signalled_record,
            remove_job_root=mock.Mock(side_effect=OSError("forced root removal failure")),
        ), self.assertRaises(BaseException) as raised:
            self.runner_roots_after(run_xcode_tests.create_launchd_job)
        signal.signal(signal_number, previous)
        return raised.exception

    def test_signal_while_building_job_record_reports_root_removal_failure(self) -> None:
        # Acceptance J4 (R54-APB0608): a real SIGTERM or Ctrl-C that stops the
        # job record keeps the root removal failure on the raised error.
        cases = (
            (signal.SIGTERM, run_xcode_tests.request_termination,
             run_xcode_tests.RunnerTerminated),
            (signal.SIGINT, signal.default_int_handler, KeyboardInterrupt),
        )
        for signal_number, handler, expected in cases:
            with self.subTest(signal=signal_number.name):
                error = self.signalled_job_record_error(signal_number, handler)
                self.assertIs(type(error), expected)
                self.assertEqual(
                    error.__notes__,
                    [
                        "launchd setup cleanup error: setup root removal failed: "
                        "forced root removal failure"
                    ],
                )

    def run_with_sigterm_cleanup(
        self, run: Callable[[argparse.Namespace], int], stderr: io.StringIO
    ) -> int:
        previous = signal.getsignal(signal.SIGTERM)
        self.addCleanup(signal.signal, signal.SIGTERM, previous)
        with fresh_termination(), mock.patch.object(
            run_xcode_tests, "run", side_effect=run
        ), mock.patch.object(run_xcode_tests.sys, "stderr", stderr):
            exit_code = run_xcode_tests.run_with_sigterm_cleanup(argparse.Namespace())
        # No job is left once the runner reports, so a late SIGTERM cannot
        # replace the reported status.
        self.assertIs(signal.getsignal(signal.SIGTERM), signal.SIG_IGN)
        return exit_code

    def test_sigterm_exit_reports_cleanup_failures_of_the_interrupted_error(self) -> None:
        primary = run_xcode_tests.SimulatorLifecycleError("invalid xcodebuild status")
        primary.add_note("xcodebuild cleanup error: bootout failed")
        primary.__notes__.append(7)

        def terminated_run(_args: argparse.Namespace) -> int:
            self.assertIs(
                signal.getsignal(signal.SIGTERM), run_xcode_tests.request_termination
            )
            try:
                raise primary
            except run_xcode_tests.SimulatorLifecycleError:
                run_xcode_tests.request_termination(signal.SIGTERM, None)
            return 1

        stderr = io.StringIO()
        self.assertEqual(self.run_with_sigterm_cleanup(terminated_run, stderr), 143)
        self.assertEqual(
            stderr.getvalue(),
            f"{SIGTERM_REPORT}\n"
            "classification=containment-cleanup-failure; "
            "xcodebuild cleanup error: bootout failed\n",
        )

    def test_sigterm_recorded_by_a_broad_handler_still_exits_terminated(self) -> None:
        def swallowing_run(_args: argparse.Namespace) -> int:
            try:
                run_xcode_tests.request_termination(signal.SIGTERM, None)
            except BaseException:
                pass
            return 0

        stderr = io.StringIO()
        self.assertEqual(self.run_with_sigterm_cleanup(swallowing_run, stderr), 143)
        self.assertEqual(stderr.getvalue(), f"{SIGTERM_REPORT}\n")

    def test_sigterm_exit_status_survives_a_closed_stderr(self) -> None:
        def terminated_run(_args: argparse.Namespace) -> int:
            run_xcode_tests.request_termination(signal.SIGTERM, None)
            return 0

        stderr = io.StringIO()
        stderr.close()
        self.assertEqual(self.run_with_sigterm_cleanup(terminated_run, stderr), 143)

    def terminated_contained_sites(
        self, root: Path, primary: BaseException
    ) -> dict[str, tuple[Callable[[], object], dict[str, object], str, list[str]]]:
        job = launchd_job(root / "job")
        job.root.mkdir()
        args = simulator_args(root)
        args.wall_deadline = time.monotonic() + 600

        def setup() -> object:
            return run_xcode_tests.spawn_contained_job(["target"], False, None)

        def lifecycle() -> object:
            return run_xcode_tests.contained_lifecycle_process(["target"], 1, None)

        def attempt() -> object:
            return run_xcode_tests.run_attempt(args, args.command, io.StringIO(), 1, 0.0, [])

        spawned = {"spawn_contained_job": mock.Mock(return_value=job)}
        passed = {**spawned, "wait_for_job_status": mock.Mock(return_value=0)}
        failed = {**spawned, "wait_for_job_status": mock.Mock(side_effect=primary)}
        observed = {**spawned, "observe_attempt": mock.Mock(return_value=(65, "failed", None))}
        unobserved = {**spawned, "observe_attempt": mock.Mock(side_effect=primary)}
        unwritten = {
            "create_launchd_job": mock.Mock(return_value=job),
            "launchd_plist": mock.Mock(side_effect=primary),
        }
        lifecycle_cleanup = "record_lifecycle_cleanup"
        attempt_cleanup = "cleanup_contained_job"
        retire = "retire_job_root"
        notes = "append_cleanup_errors"
        # site: (call, patches, step SIGTERM reaches, other cleanup steps)
        return {
            "setup": (setup, unwritten, "containment_setup_cleanup_errors", [notes]),
            "lifecycle": (lifecycle, passed, lifecycle_cleanup, [retire]),
            "lifecycle-failure": (lifecycle, failed, lifecycle_cleanup, [retire, notes]),
            "lifecycle-retire": (lifecycle, passed, retire, [lifecycle_cleanup]),
            "attempt": (attempt, observed, attempt_cleanup, [retire]),
            "attempt-failure": (attempt, unobserved, attempt_cleanup, [retire, notes]),
        }

    def terminated_direct_sites(
        self, root: Path, primary: BaseException
    ) -> dict[str, tuple[Callable[[], object], dict[str, object], str, list[str]]]:
        job = direct_job(root / "direct")
        job.root.mkdir()

        def spawn() -> object:
            return run_xcode_tests.spawn_direct_job(["target"], None)

        def complete() -> object:
            return run_xcode_tests.complete_direct_job(job, 1, None)

        passed = {
            "wait_for_direct_status": mock.Mock(return_value=0),
            "job_output": mock.Mock(return_value=""),
        }
        failed = {"wait_for_direct_status": mock.Mock(side_effect=primary)}
        unprepared = {"prepare_direct_job": mock.Mock(side_effect=primary)}
        cleanup = "cleanup_direct_job"
        remove = "remove_job_root"
        return {
            "direct-spawn": (
                spawn, unprepared, "cleanup_direct_spawn", ["append_direct_spawn_cleanup"]
            ),
            "direct": (complete, passed, cleanup, [remove]),
            "direct-failure": (complete, failed, cleanup, [remove, "append_cleanup_errors"]),
            "direct-retire": (complete, passed, remove, [cleanup]),
        }

    def test_sigterm_during_cleanup_lets_every_cleanup_site_finish(self) -> None:
        # Sites that clean up after another error keep it as the context of
        # the SIGTERM they raise, so its cleanup notes reach the report.
        interrupting = {"setup", "lifecycle-failure", "attempt-failure", "direct-spawn", "direct-failure"}
        sites = (
            "setup", "lifecycle", "lifecycle-failure", "lifecycle-retire", "attempt",
            "attempt-failure", "direct-spawn", "direct", "direct-failure", "direct-retire",
        )
        for name in sites:
            with self.subTest(site=name), tempfile.TemporaryDirectory() as directory, fresh_termination():
                root = Path(directory)
                primary = run_xcode_tests.SimulatorLifecycleError("primary failure")
                table = {
                    **self.terminated_contained_sites(root, primary),
                    **self.terminated_direct_sites(root, primary),
                }
                site, patches, step, others = table[name]
                finished: list[str] = []
                patches = {**patches, step: terminating_cleanup(finished, step)}
                patches.update({other: mock.Mock(return_value=[]) for other in others})
                with mock.patch.multiple(run_xcode_tests, **patches):
                    with self.assertRaises(run_xcode_tests.RunnerTerminated) as raised:
                        site()
                self.assertEqual(finished, [step])
                self.assertEqual([other for other in others if not patches[other].called], [])
                context = primary if name in interrupting else None
                self.assertIs(raised.exception.__context__, context)

    def final_retirement_sigterm_report(self, site: str, prior_failure: bool) -> str:
        stderr = io.StringIO()
        failure = "earlier cleanup denied"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory) / "job"
            root.mkdir()
            job = direct_job(root) if site == "direct" else launchd_job(root)

            def removal(_root: Path) -> None:
                run_xcode_tests.request_termination(signal.SIGTERM, None)
                raise OSError("final root removal denied")

            def contained_cleanup(errors: list[str], *_args: object) -> None:
                if prior_failure:
                    errors.append(failure)

            def complete(_args: argparse.Namespace) -> int:
                if site == "direct":
                    run_xcode_tests.complete_direct_job(job, 1, None)
                else:
                    run_xcode_tests.contained_lifecycle_process(["target"], 1, None)
                raise AssertionError("termination swallowed")

            with mock.patch.multiple(
                run_xcode_tests,
                wait_for_direct_status=mock.Mock(return_value=0),
                cleanup_direct_job=mock.Mock(side_effect=(
                    run_xcode_tests.SimulatorLifecycleError(failure) if prior_failure else None
                )),
                spawn_contained_job=mock.Mock(return_value=job),
                wait_for_job_status=mock.Mock(return_value=0),
                record_lifecycle_cleanup=contained_cleanup,
                bootout_job_label=mock.Mock(),
                job_output=mock.Mock(return_value=""),
                remove_job_root=mock.Mock(side_effect=removal),
            ):
                remove = run_xcode_tests.remove_job_root
                self.assertEqual(self.run_with_sigterm_cleanup(complete, stderr), 143)
                remove.assert_called_once_with(root)
            self.assertTrue(root.is_dir())
        return stderr.getvalue()

    def test_final_retirement_sigterm_preserves_cleanup_failure_report(self) -> None:
        for site, label in (("direct", "direct"), ("contained", "coalition")):
            for prior_failure in (False, True):
                with self.subTest(site=site, prior_failure=prior_failure):
                    report = self.final_retirement_sigterm_report(site, prior_failure)
                    earlier = "earlier cleanup denied; " if prior_failure else ""
                    self.assertEqual(
                        report,
                        f"{SIGTERM_REPORT}\n"
                        f"classification=containment-cleanup-failure; {label} cleanup error: "
                        f"{earlier}job root removal failed: final root removal denied\n",
                    )

    def fence_entry_sites(
        self, root: Path
    ) -> dict[str, tuple[Callable[[], object], dict[str, mock.Mock], str, object]]:
        job = launchd_job(root / "job")
        job.root.mkdir()
        direct = direct_job(root / "direct")
        direct.root.mkdir()
        args = simulator_args(root)
        args.wall_deadline = time.monotonic() + 600
        spawned = {"spawn_contained_job": mock.Mock(return_value=job), "retire_job_root": mock.Mock()}
        lifecycle = {
            **spawned,
            "wait_for_job_status": mock.Mock(return_value=0),
            "record_lifecycle_cleanup": mock.Mock(),
        }
        attempt = {
            **spawned,
            "observe_attempt": mock.Mock(return_value=(65, "failed", None)),
            "cleanup_contained_job": mock.Mock(),
        }
        completed = {
            "wait_for_direct_status": mock.Mock(return_value=0),
            "cleanup_direct_job": mock.Mock(),
            "remove_job_root": mock.Mock(),
        }
        # site: (call, patches, cleanup the failure path runs, its call)
        return {
            "lifecycle": (
                lambda: run_xcode_tests.contained_lifecycle_process(["target"], 1, None),
                lifecycle,
                "record_lifecycle_cleanup",
                mock.call(mock.ANY, job, None, True),
            ),
            "attempt": (
                lambda: run_xcode_tests.run_attempt(args, args.command, io.StringIO(), 1, 0.0, []),
                attempt,
                "cleanup_contained_job",
                mock.call(job, args.wall_deadline, True),
            ),
            "direct": (
                lambda: run_xcode_tests.complete_direct_job(direct, 1, None),
                completed,
                "cleanup_direct_job",
                mock.call(direct, None, True),
            ),
        }

    def test_sigterm_as_cleanup_starts_leaves_cleanup_to_the_failure_path(self) -> None:
        # The cleanup flag is set inside the deferred block, so a SIGTERM
        # before the block defers it leaves the cleanup to the failure path.
        for name in ("lifecycle", "attempt", "direct"):
            with self.subTest(site=name), tempfile.TemporaryDirectory() as directory, fresh_termination():
                site, patches, cleanup, expected = self.fence_entry_sites(Path(directory))[name]
                with mock.patch.multiple(run_xcode_tests, **patches), mock.patch.object(
                    run_xcode_tests.TerminationDeferred, "__enter__", first_fence_terminates()
                ):
                    with self.assertRaises(run_xcode_tests.RunnerTerminated):
                        site()
                self.assertEqual(patches[cleanup].call_args_list, [expected])

    def running_sigterm_job(
        self,
        runner: subprocess.Popen[bytes],
        private: Path,
        work: Path,
        identities: list[run_xcode_tests.ProcessIdentity | None],
    ) -> None:
        launched = wait_for_sigterm_target(runner, work / "ready.json")
        # Identities are recorded before any check, so cleanup can release them.
        identities.extend(
            run_xcode_tests.direct_process_identity(launched[name])
            for name in ("wrapper", "target", "sleeper")
        )
        self.assertNotIn(None, identities)
        labels = private_runner_labels(private)
        self.assertEqual(len(labels), 1, labels)
        self.assertEqual(launchd_service_pid(labels[0]), launched["wrapper"])
        roots = private_runner_roots(private)
        self.assertEqual(
            len([root for root in roots if root.startswith("pomodorough-xcode-tests-")]), 1, roots
        )

    def sigterm_attempt(self, burst: bool) -> tuple[dict[str, object], str, int]:
        private = private_runner_tmpdir()
        runner: subprocess.Popen[bytes] | None = None
        identities: list[run_xcode_tests.ProcessIdentity | None] = []
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            try:
                runner = start_sigterm_runner(private, work)
                try:
                    self.running_sigterm_job(runner, private, work, identities)
                except AssertionError as error:
                    # Before SIGTERM, only a runner that has exited is a setup
                    # result. Its leftovers are read before the release below.
                    if runner.poll() is None:
                        raise
                    failure = sigterm_setup_failure(runner, private, work, identities, error)
                    raise failure from error
                sent = send_sigterm(runner, burst)
                runner.wait(timeout=run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS + 10)
                stderr = sigterm_runner_stderr(work)
                outcome = sigterm_outcome(runner, private, identities, stderr)
            finally:
                release_sigterm_fixture(runner, private, identities)
        return outcome, stderr, sent

    def started_sigterm_attempt(self, burst: bool) -> tuple[dict[str, object], str, int]:
        # Only an attempt whose job started and received SIGTERM is a result.
        for attempt in range(1, SIGTERM_SETUP_ATTEMPTS + 1):
            try:
                return self.sigterm_attempt(burst)
            except SigtermSetupFailure as failure:
                failure.add_note(f"SIGTERM setup attempt {attempt} of {SIGTERM_SETUP_ATTEMPTS}")
                if not failure.retryable or attempt == SIGTERM_SETUP_ATTEMPTS:
                    raise
        raise AssertionError("SIGTERM_SETUP_ATTEMPTS must be positive")

    def assert_sigterm_contains_running_job(self, burst: bool) -> None:
        outcome, stderr, sent = self.started_sigterm_attempt(burst)
        expected = {
            "returncode": 128 + signal.SIGTERM,
            "terminated report": True,
            "cleanup failure report": False,
            "loaded jobs": [],
            "roots": [],
            "live descendants": [],
            "processes naming TMPDIR": [],
        }
        # A leak shows every leaked job, root and process at once.
        self.maxDiff = None
        self.assertEqual(outcome, expected, stderr)
        self.assertGreater(sent, 1 if burst else 0)

    @unittest.skipUnless(sys.platform == "darwin", "requires launchd")
    def test_sigterm_mid_job_leaves_no_job_root_or_descendant(self) -> None:
        self.assert_sigterm_contains_running_job(burst=False)

    @unittest.skipUnless(sys.platform == "darwin", "requires launchd")
    def test_repeated_sigterm_mid_job_leaves_no_job_root_or_descendant(self) -> None:
        self.assert_sigterm_contains_running_job(burst=True)

    def sigterm_setup_classification(
        self, returncode: int, stderr: str, leftovers: dict[str, object]
    ) -> SigtermSetupFailure:
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            (work / "runner-stderr.txt").write_text(stderr, encoding="utf-8")
            with mock.patch.object(
                sys.modules[__name__], "sigterm_leftovers", return_value=leftovers
            ):
                return sigterm_setup_failure(
                    FakeSigtermRunner(returncode), work, work, [], AssertionError("runner exited")
                )

    def test_only_a_clean_infrastructure_exit_before_sigterm_is_retryable(self) -> None:
        infrastructure = f"{SETUP_INFRASTRUCTURE_REPORT}; launchctl timed out\n"
        cleanup = f"{CONTAINMENT_CLEANUP_FAILURE_REPORT}; launchd bootout failed\n"
        exited = run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
        label = "com.pomodorough.xcode-tests.0123456789abcdef0123456789abcdef"
        root = "pomodorough-xcode-tests-0"
        cases = [
            ("clean launchctl timeout", exited, infrastructure, {}, True),
            ("loaded job", exited, infrastructure, {"loaded jobs": [label]}, False),
            ("retained root", exited, infrastructure, {"roots": [root]}, False),
            ("live descendant", exited, infrastructure, {"live descendants": [4242]}, False),
            (
                "process naming TMPDIR",
                exited,
                infrastructure,
                {"processes naming TMPDIR": ["4242 /bin/sleep 120"]},
                False,
            ),
            ("cleanup failure report", exited, infrastructure + cleanup, {}, False),
            ("evidence failure", run_xcode_tests.EVIDENCE_FAILURE, infrastructure, {}, False),
            ("runner crash", 1, "Traceback (most recent call last):\n", {}, False),
            ("infrastructure exit without its report", exited, "", {}, False),
        ]
        for name, returncode, stderr, leftover, retryable in cases:
            with self.subTest(name):
                failure = self.sigterm_setup_classification(
                    returncode, stderr, {**NO_SIGTERM_LEFTOVERS, **leftover}
                )
                self.assertEqual(failure.retryable, retryable)
                self.assertIn("SIGTERM setup failure, not a SIGTERM result", str(failure))
                self.assertIn(f"runner exit {returncode}", str(failure))
                self.assertIn(stderr, str(failure))

    def test_setup_failure_counts_a_started_job_as_leftovers(self) -> None:
        # The runner can exit just after the job publishes its pids and before
        # the test reads them, so classification reads them itself.
        sleeper = subprocess.Popen(["/bin/sleep", "30"])
        self.addCleanup(sleeper.wait)
        self.addCleanup(sleeper.kill)
        identities: list[run_xcode_tests.ProcessIdentity | None] = []
        module = sys.modules[__name__]
        with tempfile.TemporaryDirectory() as directory, mock.patch.multiple(
            module,
            private_runner_labels=mock.Mock(return_value=[]),
            processes_naming=mock.Mock(return_value=[]),
        ):
            work = Path(directory)
            infrastructure = f"{SETUP_INFRASTRUCTURE_REPORT}; launchctl timed out\n"
            (work / "runner-stderr.txt").write_text(infrastructure, encoding="utf-8")
            ready = json.dumps({"sleeper": sleeper.pid})
            (work / "ready.json").write_text(ready, encoding="utf-8")
            failure = sigterm_setup_failure(
                FakeSigtermRunner(run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE),
                work,
                work,
                identities,
                AssertionError("runner exited 127 before its job started"),
            )
        self.assertFalse(failure.retryable)
        self.assertIn(f"'live descendants': [{sleeper.pid}]", str(failure))
        # The fixture release kills what the identities name.
        self.assertEqual([identity.pid for identity in identities if identity], [sleeper.pid])

    def test_sigterm_setup_failure_is_retried_only_while_clean_and_bounded(self) -> None:
        result = (dict(NO_SIGTERM_LEFTOVERS), "", 1)

        def timeouts(count: int) -> list[object]:
            return [SigtermSetupFailure("launchctl timed out", True) for _ in range(count)]

        bound = SIGTERM_SETUP_ATTEMPTS
        unclean = SigtermSetupFailure("retained root", False)
        cases = [
            ("transient timeout", [*timeouts(1), result], 2, None),
            ("persistent timeout", [*timeouts(bound), result], bound, SigtermSetupFailure),
            ("unclean", [unclean, result], 1, SigtermSetupFailure),
            ("live runner", [AssertionError("two contained jobs"), result], 1, AssertionError),
        ]
        for name, attempts, calls, raised in cases:
            with self.subTest(name), mock.patch.object(
                self, "sigterm_attempt", side_effect=attempts
            ) as attempt:
                if raised is None:
                    self.assertEqual(self.started_sigterm_attempt(burst=False), result)
                else:
                    with self.assertRaises(raised) as caught:
                        self.started_sigterm_attempt(burst=False)
                    self.assertIs(type(caught.exception), raised)
                self.assertEqual(attempt.call_count, calls)
                if raised is SigtermSetupFailure:
                    self.assertEqual(
                        caught.exception.__notes__,
                        [f"SIGTERM setup attempt {calls} of {SIGTERM_SETUP_ATTEMPTS}"],
                    )

    def test_a_leak_after_sigterm_fails_without_a_retry(self) -> None:
        label = "com.pomodorough.xcode-tests.0123456789abcdef0123456789abcdef"
        leaked = {
            "returncode": 128 + signal.SIGTERM,
            "terminated report": True,
            "cleanup failure report": False,
            **NO_SIGTERM_LEFTOVERS,
            "loaded jobs": [label],
        }
        with mock.patch.object(
            self, "sigterm_attempt", return_value=(leaked, "runner stderr", 1)
        ) as attempt:
            with self.assertRaises(AssertionError) as caught:
                self.assert_sigterm_contains_running_job(burst=False)
        self.assertNotIsInstance(caught.exception, SigtermSetupFailure)
        self.assertIn(label, str(caught.exception))
        self.assertEqual(attempt.call_count, 1)

    def failed_sigterm_attempt(
        self, runner: FakeSigtermRunner, stderr: str
    ) -> tuple[mock.Mock, AssertionError]:
        events = mock.Mock()
        events.leftovers.return_value = dict(NO_SIGTERM_LEFTOVERS)

        def start(private: Path, work: Path) -> FakeSigtermRunner:
            (work / "runner-stderr.txt").write_text(stderr, encoding="utf-8")
            return runner

        with tempfile.TemporaryDirectory() as directory, mock.patch.multiple(
            sys.modules[__name__],
            private_runner_tmpdir=mock.Mock(return_value=Path(directory)),
            start_sigterm_runner=start,
            sigterm_leftovers=events.leftovers,
            release_sigterm_fixture=events.release,
        ):
            with self.assertRaises(AssertionError) as caught:
                self.sigterm_attempt(burst=False)
        return events, caught.exception

    def test_runner_exit_before_sigterm_is_classified_before_release(self) -> None:
        events, failure = self.failed_sigterm_attempt(
            FakeSigtermRunner(run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE),
            f"{SETUP_INFRASTRUCTURE_REPORT}; launchctl timed out\n",
        )
        self.assertIsInstance(failure, SigtermSetupFailure)
        self.assertTrue(failure.retryable)
        self.assertIn("runner exited 127 before its job started", str(failure))
        self.assertEqual([name for name, _, _ in events.mock_calls], ["leftovers", "release"])

    def test_setup_failure_of_a_live_runner_stays_a_plain_failure(self) -> None:
        stalled = AssertionError("contained job did not start within 30 seconds")
        with mock.patch.object(
            sys.modules[__name__], "wait_for_sigterm_target", side_effect=stalled
        ):
            events, failure = self.failed_sigterm_attempt(FakeSigtermRunner(None), "")
        self.assertIs(failure, stalled)
        self.assertEqual([name for name, _, _ in events.mock_calls], ["release"])

    def test_linux_lifecycle_commands_avoid_launchd(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            args = simulator_args(Path(directory))
            args.diagnostics_dir.mkdir()
            self.assert_linux_direct_lifecycle_sequence_avoids_launchd(args)

    def assert_linux_direct_lifecycle_sequence_avoids_launchd(
        self, args: argparse.Namespace
    ) -> None:
        args.wall_deadline = time.monotonic() + 5
        unavailable = run_xcode_tests.SimulatorLifecycleError("launchctl timed out")
        with mock.patch.object(
            run_xcode_tests.sys, "platform", "linux"
        ), mock.patch.object(
            run_xcode_tests, "launchctl_run", side_effect=unavailable
        ) as launchctl, mock.patch.object(
            run_xcode_tests, "spawn_contained_job", side_effect=unavailable
        ) as contained:
            listed = run_xcode_tests.lifecycle_command(
                args, "list-simulators", [sys.executable, "-c", "print('listed')"]
            )
            booted = run_xcode_tests.lifecycle_command(
                args, "boot-simulator", [sys.executable, "-c", "print('booted')"]
            )
            with self.assertRaisesRegex(
                run_xcode_tests.SimulatorLifecycleError, "generic-launchctl exited 7"
            ):
                run_xcode_tests.lifecycle_command(
                    args,
                    "generic-launchctl",
                    [
                        sys.executable,
                        "-c",
                        "import sys; print('permission denied', file=sys.stderr); sys.exit(7)",
                    ],
                )
        self.assertEqual(listed.stdout, "listed\n")
        self.assertEqual(booted.stdout, "booted\n")
        launchctl.assert_not_called()
        contained.assert_not_called()

    def successful_command_child_pid(self, source: str) -> int:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            args.wall_deadline = lifecycle_test_deadline()
            result = run_xcode_tests.lifecycle_command(
                args, "successful-command", [sys.executable, "-c", source]
            )
        match = re.search(r"CHILD_PID=(\d+)", result.stdout)
        self.assertIsNotNone(match)
        assert match is not None
        return int(match.group(1))

    def completed_contained_output(self, command: list[str]) -> str:
        deadline = (
            time.monotonic()
            + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
            + run_xcode_tests.DIRECT_WRAPPER_HANDSHAKE_SECONDS
        )
        job = run_xcode_tests.spawn_contained_job(
            command,
            False,
            deadline,
            cleanup_reserve=run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS,
        )
        cleaned = False
        try:
            returncode = run_xcode_tests.wait_for_job_status(job, 2, deadline)
            self.assertEqual(returncode, 0, run_xcode_tests.job_output(job.stderr_path))
            output = run_xcode_tests.job_output(job.stdout_path)
            run_xcode_tests.cleanup_contained_job(job, deadline, False)
            cleaned = True
            return output
        finally:
            if not cleaned:
                try:
                    run_xcode_tests.cleanup_contained_job(job, deadline, True)
                except run_xcode_tests.SimulatorLifecycleError:
                    pass
            shutil.rmtree(job.root, ignore_errors=True)

    def assert_process_exits(
        self, process: subprocess.Popen[bytes], seconds: float
    ) -> None:
        try:
            process.wait(timeout=seconds)
        except subprocess.TimeoutExpired:
            self.fail(f"direct wrapper {process.pid} still running after {seconds} s")

    def wait_until_process_exits(self, pid: int) -> bool:
        for _ in range(40):
            status = subprocess.run(
                ["ps", "-p", str(pid), "-o", "pid="],
                capture_output=True,
                check=False,
                text=True,
            )
            if not status.stdout.strip():
                return True
            time.sleep(0.05)
        return False

    def terminate_ready_contained_job(self, command: list[str], pid_path: Path) -> int:
        deadline = (
            time.monotonic()
            + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
            + 4
        )
        job = run_xcode_tests.spawn_contained_job(
            command,
            False,
            deadline,
            cleanup_reserve=run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS,
        )
        cleaned = False
        try:
            self.assertTrue(self.wait_until_file_contains(job.stdout_path, "READY"))
            run_xcode_tests.cleanup_contained_job(job, deadline, True)
            cleaned = True
            return int(pid_path.read_text(encoding="utf-8"))
        finally:
            if not cleaned:
                try:
                    run_xcode_tests.cleanup_contained_job(job, deadline, True)
                except run_xcode_tests.SimulatorLifecycleError:
                    pass
            shutil.rmtree(job.root, ignore_errors=True)

    def terminate_ready_direct_job(self, command: list[str], pid_path: Path) -> int:
        deadline = time.monotonic() + 4
        job = run_xcode_tests.spawn_direct_job(command, deadline)
        cleaned = False
        try:
            self.assertTrue(self.wait_until_file_contains(job.stdout_path, "READY"))
            run_xcode_tests.cleanup_direct_job(job, deadline, True)
            cleaned = True
            return int(pid_path.read_text(encoding="utf-8"))
        finally:
            if not cleaned:
                try:
                    run_xcode_tests.cleanup_direct_job(job, deadline, True)
                except run_xcode_tests.SimulatorLifecycleError:
                    pass
            shutil.rmtree(job.root, ignore_errors=True)

    def cleanup_after_sidecar_tamper(self, replacement: str | None) -> int:
        deadline = (
            time.monotonic()
            + run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS
            + 6
        )
        source = (
            "import subprocess,sys,time; "
            "child=subprocess.Popen([sys.executable,'-c','import time;time.sleep(30)'],"
            "stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True); "
            "print(f'CHILD_PID={child.pid}',flush=True); time.sleep(30)"
        )
        job = run_xcode_tests.spawn_contained_job(
            [sys.executable, "-c", source],
            False,
            deadline,
            cleanup_reserve=run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS,
        )
        cleaned = False
        try:
            self.assertTrue(self.wait_until_file_contains(job.stdout_path, "CHILD_PID="))
            match = re.search(r"CHILD_PID=(\d+)", run_xcode_tests.job_output(job.stdout_path))
            self.assertIsNotNone(match)
            assert match is not None
            if replacement is None:
                job.coalition_path.unlink()
            else:
                job.coalition_path.write_text(replacement, encoding="utf-8")
            run_xcode_tests.cleanup_contained_job(job, deadline, True)
            cleaned = True
            return int(match.group(1))
        finally:
            if not cleaned:
                try:
                    run_xcode_tests.cleanup_contained_job(job, deadline, True)
                except run_xcode_tests.SimulatorLifecycleError:
                    pass
            shutil.rmtree(job.root, ignore_errors=True)

    def wait_until_file_contains(self, path: Path, expected: str) -> bool:
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            try:
                if expected in path.read_text(encoding="utf-8"):
                    return True
            except FileNotFoundError:
                pass
            time.sleep(0.01)
        return False

    def test_preflight_boots_and_checks_simulator_services(self) -> None:
        args = argparse.Namespace(simulator_timeout=120)
        with mock.patch.object(run_xcode_tests, "lifecycle_command") as command:
            run_xcode_tests.boot_and_check_simulator(args, "DEVICE", "Shutdown")
        labels = [call.args[1] for call in command.call_args_list]
        self.assertEqual(
            labels,
            [
                "boot-simulator",
                "wait-for-simulator-boot",
                "check-simulator-springboard",
                "check-simulator-services",
            ],
        )

    def test_preflight_recovers_when_simulator_inventory_stalls(self) -> None:
        args = argparse.Namespace(simulator_timeout=120)
        stalled = run_xcode_tests.SimulatorLifecycleError("inventory stalled")
        with mock.patch.object(
            run_xcode_tests, "available_simulator", side_effect=stalled
        ), mock.patch.object(
            run_xcode_tests, "recover_simulator", return_value="RECOVERED"
        ) as recover:
            result = run_xcode_tests.prepare_simulator(args)
        self.assertEqual(result, ("RECOVERED", True))
        recover.assert_called_once_with(args, None, "preflight")

    def test_diagnostic_timeout_does_not_block_remaining_capture(self) -> None:
        args = argparse.Namespace(simulator_timeout=120)
        with mock.patch.object(
            run_xcode_tests,
            "lifecycle_command",
            side_effect=[run_xcode_tests.SimulatorLifecycleError("stalled"), None],
        ) as command, mock.patch.object(
            run_xcode_tests, "capture_host_process_diagnostic"
        ) as host_processes:
            run_xcode_tests.capture_simulator_diagnostics(args, "DEVICE", "failure")
        self.assertEqual(command.call_count, 2)
        self.assertTrue(all(call.kwargs["timeout"] == 20 for call in command.call_args_list))
        self.assertTrue(all(call.args[2][0] != "ps" for call in command.call_args_list))
        host_processes.assert_called_once_with(args, "failure-host-processes")

    def test_host_process_diagnostic_uses_libproc_without_sandboxed_ps(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            with mock.patch.object(
                run_xcode_tests,
                "host_process_census",
                return_value='{"pid": 22, "path": "/usr/bin/example"}\n',
            ) as census, mock.patch.object(
                run_xcode_tests.subprocess, "Popen"
            ) as launch:
                run_xcode_tests.capture_host_process_diagnostic(args, "host-processes")
            evidence = (args.diagnostics_dir / "simulator-lifecycle.log").read_text()
        census.assert_called_once()
        launch.assert_not_called()
        self.assertIn("command=['libproc', 'stable-process-census']", evidence)
        self.assertIn('"pid": 22', evidence)
        self.assertNotIn("command=['ps'", evidence)

    def test_recovery_restarts_service_after_shutdown_timeout(self) -> None:
        args = argparse.Namespace(simulator_timeout=120)
        stalled = run_xcode_tests.SimulatorLifecycleError("shutdown stalled")
        restarted = subprocess.CompletedProcess([], 0, "", "")
        with mock.patch.object(
            run_xcode_tests, "capture_simulator_diagnostics"
        ), mock.patch.object(
            run_xcode_tests, "lifecycle_command", side_effect=[stalled, restarted]
        ) as command, mock.patch.object(
            run_xcode_tests.time, "sleep"
        ), mock.patch.object(
            run_xcode_tests, "available_simulator", return_value=("NEW", "Shutdown")
        ), mock.patch.object(
            run_xcode_tests, "boot_and_check_simulator"
        ):
            recovered = run_xcode_tests.recover_simulator(args, "OLD", "attempt-1")
        self.assertEqual(recovered, "NEW")
        self.assertEqual(command.call_args_list[0].args[1], "shutdown-simulator")
        self.assertEqual(
            command.call_args_list[1].args[1], "restart-core-simulator-service"
        )

    def test_launch_failure_recovers_once_and_preserves_first_result(self) -> None:
        failure = run_xcode_tests.AttemptOutcome(
            -signal.SIGINT,
            "Failed to launch app with identifier\nNSMachErrorDomain Code=-308\n",
            "idle-timeout=300s",
            "xcodebuild process evidence",
        )
        success = run_xcode_tests.AttemptOutcome(0, "** TEST EXECUTE SUCCEEDED **\n", None, "")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.result_bundle_path.mkdir()
            with mock.patch.object(
                run_xcode_tests, "prepare_simulator", return_value=("OLD", False)
            ), mock.patch.object(
                run_xcode_tests, "run_attempt", side_effect=[failure, success]
            ) as attempts, mock.patch.object(
                run_xcode_tests, "recover_simulator", return_value="NEW"
            ) as recover:
                result = run_xcode_tests.run(args)
            preserved = args.diagnostics_dir / "attempt-1.xcresult"
            result_preserved = preserved.exists()
            timeout_evidence = (args.diagnostics_dir / "attempt-1-timeout.txt").read_text()
        self.assertEqual(result, 0)
        recover.assert_called_once_with(args, "OLD", "attempt-1")
        self.assertIn("id=OLD", attempts.call_args_list[0].args[1][2])
        self.assertIn("id=NEW", attempts.call_args_list[1].args[1][2])
        self.assertTrue(result_preserved)
        self.assertIn("classification=pre-test-launch-infrastructure-timeout", timeout_evidence)
        self.assertIn("xcodebuild process evidence", timeout_evidence)

    def test_test_failure_after_execution_starts_is_never_retried(self) -> None:
        failure = run_xcode_tests.AttemptOutcome(
            65,
            "Test Case '-[PomodoroughTests example]' started\n"
            "Failed to launch app with identifier\n** TEST FAILED **\n",
            None,
            "",
        )
        with tempfile.TemporaryDirectory() as directory:
            args = simulator_args(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "prepare_simulator", return_value=("DEVICE", False)
            ), mock.patch.object(
                run_xcode_tests, "run_attempt", return_value=failure
            ) as attempts, mock.patch.object(run_xcode_tests, "recover_simulator") as recover:
                result = run_xcode_tests.run(args)
        self.assertEqual(result, 65)
        self.assertEqual(attempts.call_count, 1)
        recover.assert_not_called()

    def test_second_launch_failure_stops_after_single_recovery(self) -> None:
        failure = run_xcode_tests.AttemptOutcome(
            65, "Failed to launch test runner: (ipc/mig) server died\n", None, ""
        )
        with tempfile.TemporaryDirectory() as directory:
            args = simulator_args(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "prepare_simulator", return_value=("OLD", False)
            ), mock.patch.object(
                run_xcode_tests, "run_attempt", side_effect=[failure, failure]
            ) as attempts, mock.patch.object(
                run_xcode_tests, "recover_simulator", return_value="NEW"
            ) as recover:
                result = run_xcode_tests.run(args)
        self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
        self.assertEqual(attempts.call_count, 2)
        self.assertEqual(recover.call_count, 1)

    def test_preflight_recovery_consumes_only_recovery_budget(self) -> None:
        failure = run_xcode_tests.AttemptOutcome(
            65, "Lost connection to testmanagerd\n", None, ""
        )
        with tempfile.TemporaryDirectory() as directory:
            args = simulator_args(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "prepare_simulator", return_value=("RECOVERED", True)
            ), mock.patch.object(
                run_xcode_tests, "run_attempt", return_value=failure
            ) as attempts, mock.patch.object(run_xcode_tests, "recover_simulator") as recover:
                result = run_xcode_tests.run(args)
        self.assertEqual(result, run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE)
        self.assertEqual(attempts.call_count, 1)
        recover.assert_not_called()

    def test_successful_child_fails_closed_when_log_write_fails(self) -> None:
        bad_log = mock.MagicMock()
        bad_log.__enter__.return_value.write.side_effect = OSError(28, "No space left")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            job = launchd_job(root / "job")
            job.root.mkdir()
            args = argparse.Namespace(
                log_path=root / "xcodebuild.log",
                diagnostics_dir=root / "diagnostics",
                command=["fake-xcodebuild"],
                idle_timeout=1,
                wall_timeout=run_xcode_tests.CONTAINED_JOB_CLEANUP_SECONDS + 4,
            )
            with mock.patch.object(Path, "open", return_value=bad_log), mock.patch.object(
                run_xcode_tests, "spawn_contained_job", return_value=job
            ), mock.patch.object(
                run_xcode_tests,
                "observe_attempt",
                return_value=(0, "** TEST EXECUTE SUCCEEDED **\n", None),
            ), mock.patch.object(
                run_xcode_tests, "cleanup_contained_job"
            ), mock.patch.object(
                run_xcode_tests, "job_output", return_value="** TEST EXECUTE SUCCEEDED **\n"
            ):
                result = run_xcode_tests.run(args)

        self.assertEqual(result, run_xcode_tests.EVIDENCE_FAILURE)

    def test_process_exit_during_atomic_signaling_is_harmless(self) -> None:
        token = (0, 0, 0, 0, 0, 2222, 0, 41)
        identity = run_xcode_tests.ProcessIdentity(2222, (10, 20), token)
        with mock.patch.object(
            run_xcode_tests, "signal_audit_token", return_value=False
        ):
            self.assertFalse(run_xcode_tests.signal_identity(identity, signal.SIGKILL))

    def test_launchd_cleanup_fails_closed_for_unknown_bootout_error(self) -> None:
        result = subprocess.CompletedProcess([], 7, "", "permission denied")
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=result
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "bootout exited 7"
                ):
                    run_xcode_tests.bootout_job(job, None)

    def test_bootout_accepts_macos_idempotent_absence(self) -> None:
        result = subprocess.CompletedProcess(
            [], 3, "", "Boot-out failed: 3: No such process\n"
        )
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=result
            ):
                warning = run_xcode_tests.bootout_job(job, None)
        self.assertIsNone(warning)

    def test_bootout_absence_recognition_is_exact(self) -> None:
        cases = (
            ("no newline", "", "No such process", True),
            ("single newline", "", "No such process\n", True),
            ("bootout prefix", "", "Boot-out failed: 3: No such process", True),
            (
                "bootout prefix newline",
                "",
                "Boot-out failed: 3: No such process\n",
                True,
            ),
            ("stdout only", "No such process", "", False),
            ("extra stdout", "permission denied", "No such process", False),
            ("mixed stderr", "", "No such process; permission denied", False),
            (
                "bootout prefix mixed",
                "",
                "Boot-out failed: 3: No such process; permission denied",
                False,
            ),
            ("extra stderr line", "", "No such process\npermission denied", False),
            ("wrong case", "", "no such process", False),
            ("leading newline", "", "\nNo such process", False),
            ("double newline", "", "No such process\n\n", False),
        )
        for name, stdout, stderr, expected in cases:
            with self.subTest(name=name):
                result = subprocess.CompletedProcess([], 3, stdout, stderr)
                self.assertIs(
                    run_xcode_tests.bootout_result_is_absent(result), expected
                )

    def test_service_absence_rejects_bootout_only_diagnostic(self) -> None:
        result = subprocess.CompletedProcess(
            [], 3, "", "Boot-out failed: 3: No such process\n"
        )
        self.assertFalse(run_xcode_tests.service_is_absent(result))

    def test_bootout_uses_bootstrap_domain_and_plist(self) -> None:
        result = subprocess.CompletedProcess([], 0, "", "")
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=result
            ) as launchctl:
                run_xcode_tests.bootout_job(job, None)
        launchctl.assert_called_once_with(
            [
                "bootout",
                f"gui/{os.getuid()}",
                str(job.root / "job.plist"),
            ],
            None,
            1.5,
            None,
        )

    def test_bootout_removes_inactive_definition_before_absence_proof(self) -> None:
        loaded = True

        def launchctl(
            arguments: list[str], *_args: object
        ) -> subprocess.CompletedProcess[str]:
            nonlocal loaded
            if arguments[0] == "bootout":
                self.assertEqual(arguments[1], f"gui/{os.getuid()}")
                self.assertTrue(arguments[2].endswith("/job.plist"))
                loaded = False
                return subprocess.CompletedProcess(arguments, 0, "", "")
            self.assertEqual(arguments, ["print", job.service])
            self.assertFalse(loaded)
            return subprocess.CompletedProcess(
                arguments, 113, "", "Could not find service\n"
            )

        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_run", side_effect=launchctl
            ), mock.patch.object(
                run_xcode_tests, "launchctl_retry", side_effect=launchctl
            ):
                run_xcode_tests.bootout_job(job, None)
                run_xcode_tests.confirm_job_absent(job, time.monotonic() + 1)
        self.assertFalse(loaded)

    def test_bootout_status_113_absence_recognition_is_exact(self) -> None:
        contextual = (
            'Bad request.\nCould not find service "com.pomodorough.xcode-tests.unit" '
            "in domain for user gui: 501"
        )
        cases = (
            ("no newline", "", "Could not find service", True),
            ("single newline", "", "Could not find service\n", True),
            ("contextual", "", contextual, True),
            ("contextual newline", "", f"{contextual}\n", True),
            ("stdout only", "Could not find service", "", False),
            ("extra stdout", "permission denied", "Could not find service", False),
            ("suffix", "", "Could not find service: permission denied", False),
            ("prefix", "", "permission denied: Could not find service", False),
            ("mixed stderr", "", "Could not find service\npermission denied", False),
            ("wrong case", "", "could not find service", False),
            ("leading newline", "", "\nCould not find service", False),
            ("double newline", "", "Could not find service\n\n", False),
            ("context suffix", "", f"{contextual}: permission denied", False),
            ("context prefix", "", f"permission denied\n{contextual}", False),
            ("context mixed", "", f"{contextual}\npermission denied", False),
            ("context case", "", contextual.replace("Could", "could"), False),
            ("context double newline", "", f"{contextual}\n\n", False),
            ("empty", "", "", False),
        )
        for name, stdout, stderr, expected in cases:
            with self.subTest(name=name):
                result = subprocess.CompletedProcess([], 113, stdout, stderr)
                self.assertIs(
                    run_xcode_tests.bootout_result_is_absent(result), expected
                )

    def test_bootout_fails_closed_for_mixed_exit_three_error(self) -> None:
        result = subprocess.CompletedProcess(
            [], 3, "", "No such process; permission denied"
        )
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=result
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "permission denied"
                ):
                    run_xcode_tests.bootout_job(job, None)

    def test_lifecycle_cleanup_accepts_macos_idempotent_absence(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "cleanup_coalition_id", return_value=77
            ), mock.patch.object(run_xcode_tests, "signal_coalition_members"), mock.patch.object(
                run_xcode_tests, "drain_coalition"
            ), mock.patch.object(
                run_xcode_tests, "bootout_job", return_value=None
            ), mock.patch.object(
                run_xcode_tests, "confirm_job_absent"
            ) as confirm:
                cleanup_error = run_xcode_tests.lifecycle_cleanup_error(job, None, False)
        self.assertIsNone(cleanup_error)
        confirm.assert_called_once_with(job, mock.ANY, True)

    def test_confirm_absence_accepts_exact_missing_service_result(self) -> None:
        result = subprocess.CompletedProcess([], 113, "", "Could not find service")
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_retry", return_value=result
            ) as launchctl:
                run_xcode_tests.confirm_job_absent(job, time.monotonic() + 1)
        launchctl.assert_called_once_with(
            ["print", job.service], mock.ANY
        )

    def test_confirm_absence_rejects_mixed_absence_diagnostic(self) -> None:
        result = subprocess.CompletedProcess(
            [], 113, "", "Could not find service\npermission denied"
        )
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_retry", return_value=result
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError,
                    "disappearance check exited 113",
                ):
                    run_xcode_tests.confirm_job_absent(job, time.monotonic() + 1)

    def test_successful_bootout_skips_redundant_print_probe(self) -> None:
        errors: list[str] = []
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            deadlines = run_xcode_tests.containment_cleanup_deadlines(
                time.monotonic() + 1
            )
            with mock.patch.object(
                run_xcode_tests, "bootout_job", return_value=None
            ) as bootout, mock.patch.object(
                run_xcode_tests, "launchctl_retry"
            ) as launchctl:
                run_xcode_tests.record_containment_finalization(
                    errors, job, None, deadlines
                )
        self.assertEqual(errors, [])
        bootout.assert_called_once()
        launchctl.assert_not_called()

    def test_failed_bootout_keeps_exact_absence_fallback(self) -> None:
        failure = run_xcode_tests.SimulatorLifecycleError("permission denied")
        absent = subprocess.CompletedProcess([], 113, "", "Could not find service")
        errors: list[str] = []
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            deadlines = run_xcode_tests.containment_cleanup_deadlines(
                time.monotonic() + 1
            )
            with mock.patch.object(
                run_xcode_tests, "bootout_job", side_effect=failure
            ), mock.patch.object(
                run_xcode_tests, "launchctl_retry", return_value=absent
            ) as launchctl:
                run_xcode_tests.record_containment_finalization(
                    errors, job, None, deadlines
                )
        self.assertEqual(errors, ["bootout failed: permission denied"])
        launchctl.assert_called_once_with(["print", job.service], mock.ANY)

    def test_confirm_absence_preserves_launchctl_timeout(self) -> None:
        failure = run_xcode_tests.SimulatorLifecycleError("launchctl timed out")
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_retry", side_effect=failure
            ):
                with self.assertRaises(run_xcode_tests.SimulatorLifecycleError) as raised:
                    run_xcode_tests.confirm_job_absent(job, time.monotonic() + 1)
        self.assertIs(raised.exception, failure)

    def test_launchd_cleanup_fails_when_service_never_disappears(self) -> None:
        result = subprocess.CompletedProcess([], 0, "state = running", "")
        with tempfile.TemporaryDirectory() as directory:
            job = launchd_job(Path(directory))
            with mock.patch.object(
                run_xcode_tests, "launchctl_run", return_value=result
            ):
                with self.assertRaisesRegex(
                    run_xcode_tests.SimulatorLifecycleError, "cleanup incomplete"
                ):
                    run_xcode_tests.confirm_job_absent(
                        job,
                        time.monotonic()
                        + run_xcode_tests.LAUNCHCTL_PROCESS_CLEANUP_SECONDS
                        + 0.05,
                    )

    def test_escaped_descendant_is_gone_after_real_timeout(self) -> None:
        result, log, _ = self.run_fake_xcode(
            """
            import subprocess
            import sys
            import time
            child = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)"],
                start_new_session=True,
            )
            print(f"ESCAPED_PID={child.pid}", flush=True)
            time.sleep(30)
            """
        )
        match = re.search(r"ESCAPED_PID=(\d+)", log)
        self.assertIsNotNone(match)
        assert match is not None
        escaped_pid = int(match.group(1))
        try:
            status = subprocess.CompletedProcess([], 0, "", "")
            for _ in range(20):
                status = subprocess.run(
                    ["ps", "-p", str(escaped_pid), "-o", "pid="],
                    capture_output=True,
                    check=False,
                    text=True,
                )
                if not status.stdout.strip():
                    break
                time.sleep(0.05)
            self.assertFalse(status.stdout.strip())
            self.assertEqual(result.returncode, 125)
        finally:
            try:
                os.kill(escaped_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def test_escaped_descendant_is_gone_after_main_process_failure(self) -> None:
        result, log, _ = self.run_fake_xcode(
            """
            import subprocess
            import sys
            child = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)"],
                start_new_session=True,
            )
            print(f"ESCAPED_PID={child.pid}", flush=True)
            raise SystemExit(65)
            """
        )
        match = re.search(r"ESCAPED_PID=(\d+)", log)
        self.assertIsNotNone(match)
        assert match is not None
        escaped_pid = int(match.group(1))
        try:
            self.assertTrue(self.wait_until_process_exits(escaped_pid))
            self.assertEqual(result.returncode, 65)
        finally:
            try:
                os.kill(escaped_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def run_fake_xcode(
        self,
        source: str,
        idle_timeout: float = 1,
        wall_timeout: float = HOSTED_ATTEMPT_WALL_TIMEOUT,
    ) -> tuple[subprocess.CompletedProcess[str], str, dict[str, str]]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            child = root / "fake_xcode.py"
            log = root / "xcodebuild.log"
            diagnostics = root / "diagnostics"
            child.write_text(textwrap.dedent(source), encoding="utf-8")
            result = subprocess.run(
                [
                    sys.executable,
                    str(RUNNER),
                    "--idle-timeout",
                    str(idle_timeout),
                    "--wall-timeout",
                    str(wall_timeout),
                    "--log-path",
                    str(log),
                    "--diagnostics-dir",
                    str(diagnostics),
                    "--completion-marker",
                    "Test Suite 'PomodoroughUITests.xctest' passed",
                    "--",
                    sys.executable,
                    str(child),
                ],
                capture_output=True,
                check=False,
                text=True,
                timeout=wall_timeout + 5,
            )
            log_content = log.read_text(encoding="utf-8") if log.exists() else ""
            evidence = {
                path.name: path.read_text(encoding="utf-8")
                for path in diagnostics.glob("*.txt")
            }
            return result, log_content, evidence

    def test_classifies_timeout_after_complete_test_summary_as_finalization(self) -> None:
        result, log, _ = self.run_fake_xcode(
            """
            import time
            print("Test Suite 'PomodoroughUITests.xctest' passed", flush=True)
            print("Test Suite 'All tests' passed", flush=True)
            print("Executed 5 tests, with 0 failures", flush=True)
            time.sleep(30)
            """
        )
        self.assertEqual(result.returncode, 124)
        self.assertIn("classification=post-test-finalization-timeout", result.stderr)
        self.assertIn("Test Suite 'All tests' passed", log)

    def test_classifies_timeout_before_complete_summary_as_test_execution(self) -> None:
        result, _, _ = self.run_fake_xcode(
            """
            import time
            print("Test Case 'example' started", flush=True)
            time.sleep(30)
            """
        )
        self.assertEqual(result.returncode, 125)
        self.assertIn("classification=test-execution-timeout", result.stderr)

    def test_wall_timeout_writes_both_timeout_evidence_files(self) -> None:
        wall_timeout = 5.0
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            child = root / "fake_xcode.py"
            log = root / "xcodebuild.log"
            diagnostics = root / "diagnostics"
            child.write_text("import time\ntime.sleep(60)\n", encoding="utf-8")
            argv = [
                "--idle-timeout", "60",
                "--wall-timeout", str(wall_timeout),
                "--log-path", str(log),
                "--diagnostics-dir", str(diagnostics),
                "--completion-marker", "Test Suite 'PomodoroughUITests.xctest' passed",
                "--", sys.executable, str(child),
            ]
            stderr = io.StringIO()
            started = time.monotonic()
            with mock.patch.multiple(
                run_xcode_tests,
                CONTAINED_JOB_CLEANUP_SECONDS=1.5,
                TIMEOUT_EVIDENCE_SECONDS=1.0,
                LAUNCHCTL_AUTHENTICATION_SECONDS=0.5,
                LIFECYCLE_BOOTSTRAP_SECONDS=0.5,
                LAUNCHCTL_PROCESS_CLEANUP_SECONDS=0.5,
                CONTAINMENT_HANDSHAKE_SECONDS=0.5,
            ), mock.patch.object(
                sys, "argv", [str(RUNNER), *argv]
            ), redirect_stderr(stderr):
                returncode = run_xcode_tests.main()
            elapsed = time.monotonic() - started
            evidence = {
                path.name: path.read_text(encoding="utf-8")
                for path in diagnostics.glob("*.txt")
            }
        expected = {"attempt-1-timeout.txt", "timeout.txt"}
        self.assertEqual(returncode, run_xcode_tests.TEST_EXECUTION_TIMEOUT, stderr.getvalue())
        self.assertIn("classification=test-execution-timeout", stderr.getvalue())
        self.assertEqual(set(evidence), expected)
        for content in evidence.values():
            self.assertIn("classification=test-execution-timeout", content)
            self.assertIn(f"wall-timeout={wall_timeout:g}s", content)
        self.assertLess(elapsed, wall_timeout + 3)

    def test_timeout_evidence_write_is_bounded_and_reaps_writer(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            args = simulator_args(root)
            args.diagnostics_dir.mkdir()
            blocked = args.diagnostics_dir / "attempt-1-timeout.txt"
            os.mkfifo(blocked)
            args.wall_deadline = time.monotonic() + 1
            started = time.monotonic()
            original_popen = subprocess.Popen
            writers: list[subprocess.Popen[bytes]] = []

            def capture_writer(*arguments: object, **options: object) -> subprocess.Popen[bytes]:
                writer = original_popen(*arguments, **options)
                writers.append(writer)
                return writer

            with mock.patch.object(
                run_xcode_tests.subprocess, "Popen", side_effect=capture_writer
            ), self.assertRaisesRegex(OSError, "write deadline expired"):
                run_xcode_tests.write_timeout_evidence(
                    args, 1, "test-execution-timeout", "wall-timeout=1s", started, ""
                )
            elapsed = time.monotonic() - started
            aggregate_written = (args.diagnostics_dir / "timeout.txt").is_file()
        self.assertEqual(len(writers), 2)
        self.assertTrue(all(writer.poll() is not None for writer in writers))
        self.assertTrue(aggregate_written)
        self.assertLess(elapsed, run_xcode_tests.EVIDENCE_WRITE_SECONDS + 0.75)

    def write_evidence_with_real_writer(self, path: Path) -> list[list[str]]:
        original_popen = subprocess.Popen
        commands: list[list[str]] = []

        def capture_writer(command: list[str], **options: object) -> subprocess.Popen[bytes]:
            commands.append(command)
            return original_popen(command, **options)

        with mock.patch.object(run_xcode_tests.subprocess, "Popen", side_effect=capture_writer):
            run_xcode_tests.write_text_bounded(
                path,
                "classification=test-execution-timeout\n",
                run_xcode_tests.evidence_write_deadline(),
            )
        return commands

    def test_timeout_evidence_writer_does_not_start_the_runner(self) -> None:
        # R54-APB08: the writer child re-executed the whole runner, and under
        # load that start alone outlasted its grant.
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "timeout.txt"
            with mock.patch.object(
                run_xcode_tests, "__file__", str(Path(directory) / "missing-runner.py")
            ):
                self.write_evidence_with_real_writer(record)
            self.assertEqual(record.read_text(), "classification=test-execution-timeout\n")

    def test_timeout_evidence_writer_ignores_caller_python_environment(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "timeout.txt"
            with mock.patch.dict(
                os.environ, {"PYTHONHOME": str(Path(directory) / "missing-home")}
            ):
                commands = self.write_evidence_with_real_writer(record)
            self.assertEqual(record.read_text(), "classification=test-execution-timeout\n")
        self.assertEqual(
            [command[:5] for command in commands],
            [[sys.executable, "-I", "-S", "-c", run_xcode_tests.EVIDENCE_WRITER_PROGRAM]],
        )

    def test_timeout_evidence_writer_reports_safe_error_text(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "missing" / "timeout.txt"
            with self.assertRaises(OSError) as raised:
                self.write_evidence_with_real_writer(record)
        self.assertEqual(
            str(raised.exception), f"[Errno {errno.ENOENT}] No such file or directory: {record}"
        )

    def write_acknowledgement_with_real_writers(self, path: Path) -> list[list[str]]:
        original_popen = subprocess.Popen
        commands: list[list[str]] = []

        def capture_writer(command: list[str], **options: object) -> subprocess.Popen[bytes]:
            commands.append(command)
            return original_popen(command, **options)

        with mock.patch.object(run_xcode_tests.subprocess, "Popen", side_effect=capture_writer):
            run_xcode_tests.write_bytes_bounded(
                path,
                b"acknowledgement",
                time.monotonic() + BOUNDED_ATOMIC_TEST_SECONDS,
                run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                "containment acknowledgement",
            )
        return commands

    def test_acknowledgement_writers_do_not_start_the_runner(self) -> None:
        # R54-APB08 stage 2: the atomic writer and directory synchronization
        # children re-executed the whole runner, and under load that start
        # outlasted the containment setup grant.
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "acknowledgement.json"
            record.write_bytes(b"original")
            with mock.patch.object(
                run_xcode_tests, "__file__", str(Path(directory) / "missing-runner.py")
            ):
                commands = self.write_acknowledgement_with_real_writers(record)
            self.assertEqual(record.read_bytes(), b"acknowledgement")
            self.assertEqual(list(Path(directory).glob("acknowledgement.*.tmp")), [])
        # One writer, then the commit and the displaced-file cleanup syncs.
        self.assertEqual(len(commands), 3)

    def test_acknowledgement_writers_ignore_caller_python_environment(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            record = Path(directory) / "acknowledgement.json"
            record.write_bytes(b"original")
            with mock.patch.dict(
                os.environ, {"PYTHONHOME": str(Path(directory) / "missing-home")}
            ):
                commands = self.write_acknowledgement_with_real_writers(record)
            self.assertEqual(record.read_bytes(), b"acknowledgement")
        isolated = [sys.executable, "-I", "-S", "-c"]
        self.assertEqual(
            [command[:5] for command in commands],
            [
                [*isolated, run_xcode_tests.ATOMIC_WRITER_PROGRAM],
                [*isolated, run_xcode_tests.DIRECTORY_SYNC_PROGRAM],
                [*isolated, run_xcode_tests.DIRECTORY_SYNC_PROGRAM],
            ],
        )

    def test_atomic_writer_child_rejects_temporary_substitution(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            record = root / "acknowledgement.json"
            record.write_bytes(b"original")
            original_popen = subprocess.Popen
            substitutes: list[Path] = []

            def substitute_then_spawn(command: list[str], **options: object) -> object:
                if not substitutes:
                    substitute = next(root.glob("acknowledgement.*.tmp"))
                    substitute.unlink()
                    substitute.write_bytes(b"substitute")
                    substitutes.append(substitute)
                return original_popen(command, **options)

            with mock.patch.object(
                run_xcode_tests.subprocess, "Popen", side_effect=substitute_then_spawn
            ), self.assertRaises(OSError) as raised:
                run_xcode_tests.write_bytes_bounded(
                    record,
                    b"acknowledgement",
                    time.monotonic() + BOUNDED_ATOMIC_TEST_SECONDS,
                    run_xcode_tests.ATOMIC_WRITER_ARGUMENT,
                    "containment acknowledgement",
                )
            self.assertEqual(str(raised.exception), "untrusted atomic temporary file")
            self.assertEqual(record.read_bytes(), b"original")
            self.assertEqual(substitutes[0].read_bytes(), b"substitute")

    def run_bounded_child(
        self,
        program: str,
        arguments: list[str],
        descriptors: tuple[int, ...] = (),
        content: bytes = b"",
    ) -> subprocess.CompletedProcess[bytes]:
        return subprocess.run(
            run_xcode_tests.isolated_child_command(program, *arguments),
            input=content,
            capture_output=True,
            check=False,
            pass_fds=descriptors,
            timeout=BOUNDED_ATOMIC_TEST_SECONDS,
        )

    def run_atomic_writer_program(
        self,
        root: Path,
        change: Callable[[Path], object] = lambda _temporary: None,
        flags: int = os.O_RDWR,
        prefix: str = "",
    ) -> tuple[subprocess.CompletedProcess[bytes], bytes]:
        temporary = root / "acknowledgement.0123456789abcdef.tmp"
        descriptor = os.open(temporary, flags | os.O_CREAT | os.O_EXCL, 0o600)
        directory_descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
        try:
            change(temporary)
            result = self.run_bounded_child(
                prefix + run_xcode_tests.ATOMIC_WRITER_PROGRAM,
                [temporary.name, str(descriptor), str(directory_descriptor)],
                (descriptor, directory_descriptor),
                b"acknowledgement",
            )
            written = os.pread(descriptor, 64, 0) if flags & os.O_RDWR else b""
        finally:
            os.close(descriptor)
            os.close(directory_descriptor)
        return result, written

    def test_atomic_writer_program_writes_only_a_trusted_temporary(self) -> None:
        untrusted = (
            b"untrusted atomic temporary file\n",
            run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE,
        )

        def substitute(temporary: Path) -> None:
            temporary.unlink()
            temporary.write_bytes(b"")

        def symlink(temporary: Path) -> None:
            temporary.unlink()
            temporary.symlink_to(temporary.with_name("elsewhere"))

        def hard_link(temporary: Path) -> None:
            os.link(temporary, temporary.with_name("second-link"))

        def rename_away(temporary: Path) -> None:
            temporary.rename(temporary.with_name("moved"))
            temporary.write_bytes(b"")

        cases: dict[str, tuple[Callable[[Path], object], tuple[bytes, int], bytes]] = {
            "trusted": (lambda _temporary: None, (b"", 0), b"acknowledgement"),
            "substituted": (substitute, untrusted, b""),
            "symlink": (symlink, untrusted, b""),
            "hard link": (hard_link, untrusted, b""),
            "renamed away": (rename_away, untrusted, b""),
            "missing": (Path.unlink, untrusted, b""),
        }
        for case, (change, expected, content) in cases.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as directory:
                result, written = self.run_atomic_writer_program(Path(directory), change)
                self.assertEqual((result.stderr, result.returncode), expected)
                self.assertEqual(written, content)

    def test_atomic_writer_program_rejects_a_non_regular_temporary(self) -> None:
        # A FIFO keeps one link, the caller's owner and its identity, so only
        # the file type check rejects it. Darwin accepts its write and fsync.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            temporary = root / "acknowledgement.0123456789abcdef.tmp"
            os.mkfifo(temporary, 0o600)
            descriptor = os.open(temporary, os.O_RDWR | os.O_NONBLOCK)
            directory_descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
            try:
                result = self.run_bounded_child(
                    run_xcode_tests.ATOMIC_WRITER_PROGRAM,
                    [temporary.name, str(descriptor), str(directory_descriptor)],
                    (descriptor, directory_descriptor),
                    b"acknowledgement",
                )
                with self.assertRaises(BlockingIOError):
                    os.read(descriptor, 64)
            finally:
                os.close(descriptor)
                os.close(directory_descriptor)
        self.assertEqual(
            (result.stderr, result.returncode),
            (
                b"untrusted atomic temporary file\n",
                run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE,
            ),
        )

    def test_atomic_writer_program_rejects_a_temporary_of_another_owner(self) -> None:
        # Only root can give a test file another owner, so a system file
        # stands in. It is opened read-only: without the owner check the
        # write fails on the descriptor instead of being refused.
        for path in ("/etc/hosts", "/etc/shells", "/etc/passwd"):
            candidate = Path(os.path.realpath(path))
            try:
                status = candidate.lstat()
            except OSError:
                continue
            if (
                stat.S_ISREG(status.st_mode)
                and status.st_nlink == 1
                and status.st_uid != os.geteuid()
            ):
                break
        else:
            self.skipTest("no regular single-link file of another owner")
        descriptor = os.open(candidate, os.O_RDONLY)
        directory_descriptor = os.open(candidate.parent, os.O_RDONLY | os.O_DIRECTORY)
        try:
            result = self.run_bounded_child(
                run_xcode_tests.ATOMIC_WRITER_PROGRAM,
                [candidate.name, str(descriptor), str(directory_descriptor)],
                (descriptor, directory_descriptor),
                b"acknowledgement",
            )
        finally:
            os.close(descriptor)
            os.close(directory_descriptor)
        self.assertEqual(
            (result.stderr, result.returncode),
            (
                b"untrusted atomic temporary file\n",
                run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE,
            ),
        )

    def test_atomic_writer_program_checks_the_temporary_after_writing(self) -> None:
        substitute_after_fsync = textwrap.dedent(
            """
            import os
            import sys
            real_fsync = os.fsync
            def substituting_fsync(descriptor):
                real_fsync(descriptor)
                directory = int(sys.argv[3])
                os.unlink(sys.argv[1], dir_fd=directory)
                flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL
                os.close(os.open(sys.argv[1], flags, 0o600, dir_fd=directory))
            os.fsync = substituting_fsync
            """
        )
        with tempfile.TemporaryDirectory() as directory:
            result, written = self.run_atomic_writer_program(
                Path(directory), prefix=substitute_after_fsync
            )
        self.assertEqual(
            (result.stderr, result.returncode),
            (
                b"untrusted atomic temporary file\n",
                run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE,
            ),
        )
        self.assertEqual(written, b"acknowledgement")

    def test_atomic_writer_program_reports_safe_errors(self) -> None:
        failure = run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
        with tempfile.TemporaryDirectory() as directory:
            result, _ = self.run_atomic_writer_program(
                Path(directory), flags=os.O_RDONLY
            )
        self.assertEqual(
            (result.stderr, result.returncode),
            (f"[Errno {errno.EBADF}] Bad file descriptor\n".encode(), failure),
        )
        for arguments in ([], ["name", "3"], ["name", "x", "4"], ["name", "3", "-4"]):
            with self.subTest(arguments=arguments):
                result = self.run_bounded_child(
                    run_xcode_tests.ATOMIC_WRITER_PROGRAM, arguments
                )
                self.assertEqual(
                    (result.stderr, result.returncode),
                    (b"invalid atomic-writer arguments\n", failure),
                )

    def test_directory_sync_program_reports_safe_errors(self) -> None:
        failure = run_xcode_tests.PRETEST_INFRASTRUCTURE_FAILURE
        closed = os.open(os.devnull, os.O_RDONLY)
        os.close(closed)
        cases = {
            "closed descriptor": (
                [str(closed)],
                f"[Errno {errno.EBADF}] Bad file descriptor\n".encode(),
            ),
            "no descriptor": ([], b"invalid directory-sync arguments\n"),
            "non-numeric": (["x"], b"invalid directory-sync arguments\n"),
        }
        for case, (arguments, stderr) in cases.items():
            with self.subTest(case=case):
                result = self.run_bounded_child(
                    run_xcode_tests.DIRECTORY_SYNC_PROGRAM, arguments
                )
                self.assertEqual((result.stderr, result.returncode), (stderr, failure))
        with tempfile.TemporaryDirectory() as directory:
            descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
            try:
                result = self.run_bounded_child(
                    run_xcode_tests.DIRECTORY_SYNC_PROGRAM, [str(descriptor)], (descriptor,)
                )
            finally:
                os.close(descriptor)
        self.assertEqual((result.stderr, result.returncode), (b"", 0))

    @unittest.skipUnless(sys.platform == "darwin", "requires Darwin launchd")
    def test_slow_runner_start_keeps_the_timeout_class(self) -> None:
        # R54-APB08 stage 2: when a whole-runner start of an acknowledgement
        # writer outlasted the setup grant, a test timeout became a
        # containment setup failure.
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / "sitecustomize.py").write_text(
                textwrap.dedent(
                    """
                    import sys
                    import time
                    if {"--atomic-writer", "--directory-sync"} & set(sys.argv):
                        time.sleep(30)
                    """
                ),
                encoding="utf-8",
            )
            with mock.patch.dict(os.environ, {"PYTHONPATH": directory}):
                result, _, _ = self.run_fake_xcode(
                    """
                    import time
                    print("Test Case '-[PomodoroughUITests example]' started", flush=True)
                    time.sleep(30)
                    """
                )
        self.assertEqual(
            result.returncode, run_xcode_tests.TEST_EXECUTION_TIMEOUT, result.stderr
        )
        self.assertIn("classification=test-execution-timeout", result.stderr)

    def test_setup_directory_failure_is_classified_as_evidence_failure(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            args = simulator_args(Path(directory))
            stderr = io.StringIO()
            failure = OSError("disk full")
            with mock.patch.object(Path, "mkdir", side_effect=failure), mock.patch(
                "sys.stderr", stderr
            ):
                result = run_xcode_tests.run(args)
        self.assertEqual(result, run_xcode_tests.EVIDENCE_FAILURE)
        self.assertIn("classification=evidence-write-failure; disk full", stderr.getvalue())

    def test_unit_summary_does_not_hide_stalled_ui_execution(self) -> None:
        result, _, _ = self.run_fake_xcode(
            """
            import time
            print("✔ Test run with 420 tests in 18 suites passed after 20 seconds.", flush=True)
            print("Test Case '-[PomodoroughUITests example]' started", flush=True)
            time.sleep(30)
            """
        )
        self.assertEqual(result.returncode, 125)
        self.assertIn("classification=test-execution-timeout", result.stderr)

    def test_zero_test_xctest_shell_does_not_count_as_scheme_completion(self) -> None:
        result, _, _ = self.run_fake_xcode(
            """
            import time
            print("Test Suite 'All tests' passed", flush=True)
            print("Executed 0 tests, with 0 failures", flush=True)
            print("◇ Test run started.", flush=True)
            time.sleep(30)
            """
        )
        self.assertEqual(result.returncode, 125)
        self.assertIn("classification=test-execution-timeout", result.stderr)

    def test_preserves_child_test_failure_exit_code(self) -> None:
        result, log, _ = self.run_fake_xcode(
            """
            print("** TEST FAILED **", flush=True)
            raise SystemExit(65)
            """
        )
        self.assertEqual(result.returncode, 65)
        self.assertIn("** TEST FAILED **", log)
        self.assertNotIn("classification=", result.stderr)

    def test_successful_child_exits_zero(self) -> None:
        result, log, _ = self.run_fake_xcode(
            """
            print("** TEST EXECUTE SUCCEEDED **", flush=True)
            """
        )
        self.assertEqual(result.returncode, 0)
        self.assertIn("** TEST EXECUTE SUCCEEDED **", log)


class XcodeWorkflowTests(unittest.TestCase):
    def test_ios_tests_are_split_bounded_and_retained(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("build-for-testing", workflow)
        self.assertIn("scripts/run_xcode_tests.py", workflow)
        self.assertIn("test-without-building", workflow)
        self.assertIn("--completion-marker \"Test Suite 'PomodoroughUITests.xctest' passed\"", workflow)
        self.assertIn("-resultBundlePath \"$IOS_RESULT_BUNDLE\"", workflow)
        self.assertIn('test -d "$IOS_RESULT_BUNDLE"', workflow)
        self.assertIn("if: ${{ always() }}", workflow)
        self.assertIn("actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02", workflow)
        self.assertIn("if-no-files-found: error", workflow)


if __name__ == "__main__":
    unittest.main()
