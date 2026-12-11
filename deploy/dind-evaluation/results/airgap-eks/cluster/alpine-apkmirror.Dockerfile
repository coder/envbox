# alpine:3.20 with its package repositories pointed at the in-cluster
# partial mirror (apk-mirror service in the dind-eval namespace).
FROM docker.io/library/alpine:3.20@sha256:d9e853e87e55526f6b2917df91a2115c36dd7c696a35be12163d44e6e2a4b6bc
RUN printf 'http://apk-mirror.dind-eval.svc.cluster.local/v3.20/main\nhttp://apk-mirror.dind-eval.svc.cluster.local/v3.20/community\n' > /etc/apk/repositories
