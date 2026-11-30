# k8s-local-lab-setup
Guideline repository for setting personal kubernetes in personal server

## Requirements
- Linux Ubuntu
- Docker
- kind and kubectl
- Helm
- Cloudflare Tunnel

## Features
- Cluster with default `1 control plane node` and `2 worker nodes` (Customizable in `kind-config.yaml`)
- Ingress Controller (Traefik)
- Kubernetes Dashboard (Headlamp)
- Argo CD
- Hashicorp Vault
- Prometheus & Grafana 

![Architecture](./image/architecture.png)