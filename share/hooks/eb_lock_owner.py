"""EasyBuild hook that ties each installation lock to the eb process behind it.

EasyBuild's lock is an empty directory, so nobody can tell whether the build
that made it still runs. This hook keeps one file beside the locks, locked for
the life of the eb process, and puts a link to it into each lock that the
process makes. The kernel unlocks the file when the process ends, however it
ends. `eb-pipeline exec clear-locks` follows the link.

The lock is a record lock (fcntl). On GPFS every node sees it, and a flock can
stay on its own node.

Name this file with --hooks, or call link_locks(self) at the start of the
pre_fetch_hook in your own hooks file.
"""

import atexit
import fcntl
import json
import os
import socket
import uuid

from easybuild.tools import filetools

_files = {}


def _job():
    """This Slurm job as squeue prints it, or None."""
    env = os.environ.get
    if env('SLURM_ARRAY_JOB_ID') and env('SLURM_ARRAY_TASK_ID'):
        return '%s_%s' % (env('SLURM_ARRAY_JOB_ID'), env('SLURM_ARRAY_TASK_ID'))
    if env('SLURM_HET_JOB_ID') and env('SLURM_HET_JOB_OFFSET'):
        return '%s+%s' % (env('SLURM_HET_JOB_ID'), env('SLURM_HET_JOB_OFFSET'))
    return env('SLURM_JOB_ID')


def _boot():
    """The ID of this boot of this machine, or None."""
    try:
        with open('/proc/sys/kernel/random/boot_id') as text:
            return text.read().strip()
    except (IOError, OSError):
        return None


def _leave(pid, path):
    """Remove the file when the process ends by itself, and not in a fork of it."""
    if os.getpid() == pid:
        try:
            os.unlink(path)
        except OSError:
            pass


def _own_file(locks_dir):
    """The name of this process's file in one directory of locks."""
    if locks_dir not in _files:
        host, pid = socket.gethostname(), os.getpid()
        name = '.eb-%s-%d-%s' % (host, pid, uuid.uuid4().hex[:8])
        path = os.path.join(locks_dir, name)
        # Nothing closes this descriptor and nothing else here opens the file:
        # a record lock ends when its process closes any descriptor of the file.
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o664)
        try:
            fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            record = {'host': host, 'boot': _boot(), 'pid': pid, 'job': _job()}
            os.write(fd, (json.dumps(record) + '\n').encode('ascii'))
            os.fsync(fd)
        except (IOError, OSError):
            os.unlink(path)
            os.close(fd)
            raise
        atexit.register(_leave, pid, path)
        _files[locks_dir] = name
    return _files[locks_dir]


def link_locks(self, *args, **kwargs):
    """Link the locks of this process to its file. A build goes on without a link."""
    for name in list(filetools.global_lock_names):
        lock = filetools.det_lock_path(name)
        link = os.path.join(lock, 'owner')
        try:
            if os.path.isdir(lock) and not os.path.lexists(link):
                os.symlink(os.path.join('..', _own_file(os.path.dirname(lock))), link)
        except (IOError, OSError) as err:
            self.log.warning("lock %s has no link to its eb process: %s", lock, err)


# EasyBuild takes its lock right before the fetch step. Only --sanity-check-only
# skips that step.
pre_fetch_hook = link_locks
pre_sanitycheck_hook = link_locks
