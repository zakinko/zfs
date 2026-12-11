from xdrdef.nfs4_const import *
from .environment import check
import os

def _fh(env, name):
    c = env.c1
    c.init_connection()
    # OVDIR names the directory from the server's root, as a/b
    d = os.environ.get("OVDIR")
    base = [x.encode() for x in d.split("/")] if d else env.opts.path[:-1]
    return c, c.do_getfh(base + [name.encode()])

def testOwnerWrite(t, env):
    """WRITE with the anonymous stateid to a file the caller may not write

    FLAGS: ownerov
    CODE: OWNOV1
    """
    c, fh = _fh(env, os.environ.get("OVW", "w"))
    res = c.write_file(fh, b"owner override\n", 0)
    t.pass_warn("WRITE status %s" % nfsstat4[res.status])

def testOwnerRead(t, env):
    """READ with the anonymous stateid of a file the caller may not read

    FLAGS: ownerov
    CODE: OWNOV2
    """
    c, fh = _fh(env, os.environ.get("OVR", "r"))
    res = c.read_file(fh, 0, 64)
    t.pass_warn("READ status %s" % nfsstat4[res.status])
