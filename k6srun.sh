cd ~/cka-shared
kubectl create namespace k6
kubectl create configmap brewqueue-load-test -n k6 --from-file=load-test.js

kubectl delete testrun brewqueue-load -n k6
kubectl apply -f k6-testrun.yaml
kubectl get testrun -n k6 -w
