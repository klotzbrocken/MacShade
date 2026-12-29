"""Generate the GL/Vulkan loader from the checked-in ReShade registry, offline."""
from pathlib import Path
import re
import subprocess
import sys
import shutil
import tempfile

deps = Path(__file__).resolve().parents[1] / 'reshade' / 'deps'
config = (deps / 'CMakeLists.txt').read_text()
def options(key):
    values = re.search(r'set\(' + key + r'\s+([^)]*)\)', config)[1]
    return ','.join(values.replace(';', ' ').split())

# --reproducible reads XML from glad.files. Stage ReShade's newer registry there.
with tempfile.TemporaryDirectory() as work:
    package = Path(work) / 'glad'
    shutil.copytree(deps / 'glad' / 'glad', package)
    for xml in (deps / 'khronos').glob('*.xml'):
        shutil.copyfile(xml, package / 'files' / xml.name)
    subprocess.run([sys.executable, '-m', 'glad', '--reproducible', '--out-path', str(deps / 'glad' / 'target'),
                    '--api', options('GLAD_APIS'), '--extensions', options('GLAD_EXTENSIONS') + ',VK_EXT_metal_surface,VK_EXT_metal_objects', 'c', '--mx'],
                   cwd=work, check=True)
