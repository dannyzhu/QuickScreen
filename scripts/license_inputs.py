"""Inputs to the release notice inventory, ignoring only our local Windows build number."""
import hashlib
import re


def digest(path):
    data = path.read_bytes().replace(b'\r\n', b'\n')
    if path.name == 'Cargo.lock':
        data = re.sub(rb'(name = "quickscreen-win-(?:kit|sys)"\nversion = ")\d+\.\d+\.\d+"',
                      rb'\1LOCAL"', data)
    return hashlib.sha256(data).hexdigest()
