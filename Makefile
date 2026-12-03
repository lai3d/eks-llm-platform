# Day-0 flow:  make infra  ->  make kubeconfig  ->  make platform  ->  make nodepools
# Then deploy a model with `make deploy-base` and submit jobs from training/jobs/.

SHELL := /bin/bash
TF    := terraform -chdir=terraform

# Chart versions. Bump deliberately; see docs/operations.md.
KARPENTER_VERSION     := 1.15.1
KUEUE_VERSION         := 0.21.0
JOBSET_VERSION        := 0.13.1
KEDA_VERSION          := 2.21.1
NVIDIA_PLUGIN_VERSION := 0.20.2
DCGM_VERSION          := 4.10.0
PROM_STACK_VERSION    := 94.4.1
EFA_PLUGIN_VERSION    := v0.5.35

tf_out = $(shell $(TF) output -raw $(1) 2>/dev/null)

export CLUSTER_NAME        = $(call tf_out,cluster_name)
export KARPENTER_NODE_ROLE = $(call tf_out,karpenter_node_role_name)
export MODELS_BUCKET       = $(call tf_out,models_bucket)
export ARTIFACTS_BUCKET    = $(call tf_out,artifacts_bucket)

.PHONY: infra kubeconfig platform nodepools deploy-base burst-up burst-down validate

infra: ## Create VPC, EKS, IAM and S3
	$(TF) init
	$(TF) apply

kubeconfig:
	aws eks update-kubeconfig --region $(call tf_out,region) --name $(CLUSTER_NAME)

platform: ## Install cluster add-ons (idempotent)
	helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter \
	  --version $(KARPENTER_VERSION) -n kube-system \
	  --set settings.clusterName=$(CLUSTER_NAME) \
	  --set settings.interruptionQueue=$(call tf_out,karpenter_queue_name) \
	  --set nodeSelector."llm-platform/pool"=system --wait
	helm upgrade --install nvidia-device-plugin nvidia-device-plugin \
	  --repo https://nvidia.github.io/k8s-device-plugin --version $(NVIDIA_PLUGIN_VERSION) \
	  -n kube-system -f platform/nvidia-device-plugin-values.yaml
	helm upgrade --install kube-prometheus-stack kube-prometheus-stack \
	  --repo https://prometheus-community.github.io/helm-charts --version $(PROM_STACK_VERSION) \
	  -n monitoring --create-namespace -f platform/monitoring/kube-prometheus-stack-values.yaml --wait
	helm upgrade --install dcgm-exporter dcgm-exporter \
	  --repo https://nvidia.github.io/dcgm-exporter/helm-charts --version $(DCGM_VERSION) \
	  -n monitoring -f platform/monitoring/dcgm-exporter-values.yaml
	kubectl apply -f platform/monitoring/gpu-alerts.yaml
	helm upgrade --install jobset oci://registry.k8s.io/jobset/charts/jobset \
	  --version $(JOBSET_VERSION) -n jobset-system --create-namespace --wait
	helm upgrade --install kueue oci://registry.k8s.io/kueue/charts/kueue \
	  --version $(KUEUE_VERSION) -n kueue-system --create-namespace \
	  -f platform/kueue/values.yaml --wait
	helm upgrade --install keda keda \
	  --repo https://kedacore.github.io/charts --version $(KEDA_VERSION) \
	  -n keda --create-namespace --wait
	kubectl apply -f platform/kueue/queues.yaml
	kubectl apply -f platform/gateway/litellm.yaml

nodepools: ## Create Karpenter node classes and pools
	envsubst '$$CLUSTER_NAME $$KARPENTER_NODE_ROLE' < nodepools/nodeclasses.yaml | kubectl apply -f -
	kubectl apply -f nodepools/nodepools.yaml

deploy-base: ## Deploy the shared base model with multi-LoRA serving
	envsubst '$$MODELS_BUCKET' < inference/vllm-base.yaml | kubectl apply -f -

# Burst training pool. Set the burst_* variables in terraform.tfvars first.
burst-up: ## Create the multi-node P5 pool, FSx for Lustre and the burst queue
	$(TF) apply -var burst_enabled=true
	helm upgrade --install aws-efa-k8s-device-plugin aws-efa-k8s-device-plugin \
	  --repo https://aws.github.io/eks-charts --version $(EFA_PLUGIN_VERSION) -n kube-system \
	  --set nodeSelector."llm-platform/pool"=train-burst \
	  --set tolerations[0].operator=Exists
	BURST_GPUS=$$(( $$($(TF) output -raw burst_node_count) * 8 )) \
	BURST_EFAS=$$(( $$($(TF) output -raw burst_node_count) * $$($(TF) output -raw burst_efa_per_node) )) \
	  envsubst '$$BURST_GPUS $$BURST_EFAS' < platform/kueue/burst.yaml | kubectl apply -f -
	FSX_ID=$$($(TF) output -raw burst_fsx_id) \
	FSX_DNS=$$($(TF) output -raw burst_fsx_dns_name) \
	FSX_MOUNT=$$($(TF) output -raw burst_fsx_mount_name) \
	FSX_GIB=$$($(TF) output -raw burst_fsx_storage_gib) \
	  envsubst '$$FSX_ID $$FSX_DNS $$FSX_MOUNT $$FSX_GIB' < training/jobs/burst-storage.yaml | kubectl apply -f -

burst-down: ## Tear the burst pool down. Make sure results are in S3 first.
	-kubectl delete -f training/jobs/burst-storage.yaml --ignore-not-found
	-kubectl delete -f platform/kueue/burst.yaml --ignore-not-found
	-helm uninstall aws-efa-k8s-device-plugin -n kube-system
	$(TF) apply -var burst_enabled=false

validate: ## Static checks; needs no AWS credentials or cluster
	$(TF) fmt -check -recursive
	$(TF) init -backend=false -input=false >/dev/null
	$(TF) validate
	ruby -ryaml -e 'ARGV.each { |f| YAML.load_stream(File.read(f)) }; puts "#{ARGV.size} YAML files parse"' \
	  $$(git ls-files -co --exclude-standard '*.yaml')
