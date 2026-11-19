"""Small Streamlit dashboard for the analytical platform.

Reads CSV files from s3://$DATASETS_BUCKET/datasets/ (the same shared prefix
notebook users read). With no bucket set, or nothing in it, it falls back to
generated sample data so the container runs anywhere.
"""

import io
import os

import boto3
import numpy as np
import pandas as pd
import streamlit as st

BUCKET = os.environ.get("DATASETS_BUCKET")
PREFIX = "datasets/"

st.set_page_config(page_title="Analytical Platform dashboard", layout="wide")


@st.cache_data(ttl=300)
def list_datasets() -> list[str]:
    if not BUCKET:
        return []
    s3 = boto3.client("s3")
    pages = s3.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix=PREFIX)
    return [o["Key"] for p in pages for o in p.get("Contents", []) if o["Key"].endswith(".csv")]


@st.cache_data(ttl=300)
def load(key: str) -> pd.DataFrame:
    body = boto3.client("s3").get_object(Bucket=BUCKET, Key=key)["Body"].read()
    return pd.read_csv(io.BytesIO(body))


def sample() -> pd.DataFrame:
    rng = np.random.default_rng(42)
    days = pd.date_range("2026-01-01", periods=180, freq="D")
    return pd.DataFrame(
        {
            "date": days,
            "cases_opened": rng.poisson(120, len(days)),
            "cases_closed": rng.poisson(115, len(days)),
        }
    )


st.title("Analytical Platform dashboard")

keys = list_datasets()
if keys:
    key = st.selectbox("Dataset", keys)
    df = load(key)
    st.caption(f"s3://{BUCKET}/{key}")
else:
    df = sample()
    st.info("No CSV files under datasets/ yet, so this shows generated sample data.")

st.dataframe(df.head(50), use_container_width=True)

numeric = df.select_dtypes("number").columns.tolist()
if numeric:
    cols = st.multiselect("Columns to chart", numeric, default=numeric[:2])
    if cols:
        x = "date" if "date" in df.columns else None
        st.line_chart(df, x=x, y=cols)
