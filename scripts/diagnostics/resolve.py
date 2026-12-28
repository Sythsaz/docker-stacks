import socket

try:
    print("sythsaz.dpdns.org resolves to: ", socket.gethostbyname("sythsaz.dpdns.org"))
except OSError as e:
    print("sythsaz.dpdns.org DNS error:", e)

try:
    print("sythsaz.ca resolves to: ", socket.gethostbyname("sythsaz.ca"))
except OSError as e:
    print("sythsaz.ca DNS error:", e)
