import os, sys, time
path, jump = sys.argv[1], float(sys.argv[2])
tmp = path + ".tmp"
while True:
    with open("/proc/uptime") as f:
        up = float(f.read().split()[0])
    with open(tmp, "w") as f:
        f.write("%.2f 0.00\n" % (up + jump))
    os.replace(tmp, path)
    time.sleep(0.003)
