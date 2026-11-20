# Notebook image for JupyterHub users: upstream Jupyter scipy image plus the
# tools to work with the user's S3 folder. Built and Trivy-scanned in CI,
# pushed to ECR, then set as singleuser_image in the apps stack.
ARG BASE_TAG=2026-11-16
FROM quay.io/jupyter/scipy-notebook:${BASE_TAG}

# boto3 picks up EKS Pod Identity credentials automatically
# (AWS_CONTAINER_CREDENTIALS_FULL_URI is injected into the pod).
RUN pip install --no-cache-dir \
      "boto3>=1.35,<2" \
      "s3fs>=2024.10" \
      "pyarrow>=17" \
 && fix-permissions "${CONDA_DIR}" \
 && fix-permissions "/home/${NB_USER}"

COPY --chown=${NB_UID}:${NB_GID} s3-quickstart.ipynb /opt/examples/s3-quickstart.ipynb

# The base image already runs as jovyan, but say so explicitly: scanners
# (Trivy DS-0002) and readers should not have to know the base image.
USER ${NB_UID}
